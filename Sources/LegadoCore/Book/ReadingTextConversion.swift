import Foundation

/// Simplified/Traditional Chinese presentation for chapter body text.
///
/// The conversion is a *display* transform only: the stored chapter content and
/// every persisted reading position stay in the original UTF-16 coordinate
/// space. Offsets handed to the reader UI are display offsets and are mapped
/// back to source offsets before they are saved.
public enum ReadingTextConversionMode: Int, Codable, CaseIterable, Identifiable, Sendable {
    case original = 0
    case simplified = 1
    case traditional = 2

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .original: "原文"
        case .simplified: "简体"
        case .traditional: "繁体"
        }
    }

    public var detail: String {
        switch self {
        case .original: "保持书源原文，不做简繁转换"
        case .simplified: "把正文显示为简体中文"
        case .traditional: "把正文显示为繁體中文"
        }
    }

    /// Foundation's ICU transform for this mode. `.original` has none.
    var transform: StringTransform? {
        switch self {
        case .original: nil
        case .simplified: StringTransform("Traditional-Simplified")
        case .traditional: StringTransform("Simplified-Traditional")
        }
    }

    public init(rawValueOrDefault value: Int) {
        self = ReadingTextConversionMode(rawValue: value) ?? .original
    }
}

/// Converted chapter text together with a display-offset ↔ source-offset map.
public struct ReadingTextConversionResult: Sendable {
    public let mode: ReadingTextConversionMode
    /// Original, unconverted content. Persisted content always stays this.
    public let source: String
    /// Converted content shown to the reader.
    public let text: String
    private let mapper: ReadingTextConversionMapper?

    fileprivate init(mode: ReadingTextConversionMode, source: String, text: String, mapper: ReadingTextConversionMapper?) {
        self.mode = mode
        self.source = source
        self.text = text
        self.mapper = mapper
    }

    public static func identity(_ value: String, mode: ReadingTextConversionMode = .original) -> ReadingTextConversionResult {
        ReadingTextConversionResult(mode: mode, source: value, text: value, mapper: nil)
    }

    /// True when the displayed text is byte-for-byte the source text, so offsets
    /// coincide.
    public var isIdentity: Bool { mapper == nil }

    /// False only for pathological text where Foundation's transform changed the
    /// UTF-16 length in a way that cannot be attributed per source character;
    /// the mapping is then a monotone proportional approximation.
    public var isExactMapping: Bool { mapper?.exactMapping ?? true }

    public var displayLength: Int { text.utf16.count }
    public var sourceLength: Int { source.utf16.count }

    /// Maps a display UTF-16 offset to the source offset it came from.
    public func sourceOffset(forDisplayOffset offset: Int) -> Int {
        let clamped = min(max(offset, 0), displayLength)
        guard let mapper else { return min(clamped, sourceLength) }
        if mapper.usesIdentityOffsets { return clamped }
        return mapper.boundaries()[clamped]
    }

    /// Maps a source UTF-16 offset to the first display offset that renders it.
    public func displayOffset(forSourceOffset offset: Int) -> Int {
        let clamped = min(max(offset, 0), sourceLength)
        guard let mapper else { return min(clamped, displayLength) }
        if mapper.usesIdentityOffsets { return clamped }
        return mapper.displayOffset(forSourceOffset: clamped)
    }

    /// Maps a display UTF-16 range (page range, selection, bookmark span) back to
    /// the persisted source coordinates.
    public func sourceRange(forDisplayRange range: NSRange) -> NSRange {
        let start = sourceOffset(forDisplayOffset: range.location)
        let end = sourceOffset(forDisplayOffset: range.location + max(range.length, 0))
        return NSRange(location: start, length: max(end - start, 0))
    }

    /// Maps a source UTF-16 range to the display range that renders it.
    public func displayRange(forSourceRange range: NSRange) -> NSRange {
        let start = displayOffset(forSourceOffset: range.location)
        let end = displayOffset(forSourceOffset: range.location + max(range.length, 0))
        return NSRange(location: start, length: max(end - start, 0))
    }
}

/// Thread-safe lazy boundary table. Building it costs one script-transform call
/// per source character, so it is only paid when an offset actually has to be
/// mapped (saving progress, restoring a position, bookmarking).
final class ReadingTextConversionMapper: @unchecked Sendable {
    private let source: String
    private let text: String
    private let transform: StringTransform
    private let lock = NSLock()
    private var cachedBoundaries: [Int]?
    private var cachedExact = true
    private var cachedIdentityOffsets: Bool?

    init(source: String, text: String, transform: StringTransform) {
        self.source = source
        self.text = text
        self.transform = transform
    }

    var exactMapping: Bool {
        if usesIdentityOffsets { return true }
        _ = boundaries()
        return lock.locked { cachedExact }
    }

    /// True when every scalar still occupies the same UTF-16 width, so display
    /// and source offsets coincide. Foundation's 简繁 transforms replace Han
    /// scalars one-for-one, which makes this the common path: no boundary table
    /// is built and no ICU transform runs per character.
    var usesIdentityOffsets: Bool {
        lock.lock()
        if let cachedIdentityOffsets {
            lock.unlock()
            return cachedIdentityOffsets
        }
        lock.unlock()
        let identity = Self.hasAlignedScalarWidths(source: source, text: text)
        lock.lock()
        if cachedIdentityOffsets == nil { cachedIdentityOffsets = identity }
        let result = cachedIdentityOffsets ?? identity
        lock.unlock()
        return result
    }

    /// Walks both scalar sequences once, comparing UTF-16 widths only. Matching
    /// widths at every scalar mean matching UTF-16 boundary positions, so
    /// offsets are identical even inside surrogate pairs and combining clusters.
    static func hasAlignedScalarWidths(source: String, text: String) -> Bool {
        guard source.utf16.count == text.utf16.count else { return false }
        var sourceScalars = source.unicodeScalars.makeIterator()
        var displayScalars = text.unicodeScalars.makeIterator()
        while true {
            switch (sourceScalars.next(), displayScalars.next()) {
            case (nil, nil):
                return true
            case let (sourceScalar?, displayScalar?):
                let sourceWidth = sourceScalar.value > 0xFFFF ? 2 : 1
                guard sourceWidth == (displayScalar.value > 0xFFFF ? 2 : 1) else { return false }
            default:
                return false
            }
        }
    }

    func boundaries() -> [Int] {
        lock.lock()
        if let cachedBoundaries {
            lock.unlock()
            return cachedBoundaries
        }
        lock.unlock()
        let built = Self.buildBoundaries(source: source, text: text, transform: transform)
        lock.lock()
        if cachedBoundaries == nil {
            cachedBoundaries = built.boundaries
            cachedExact = built.exact
        }
        let result = cachedBoundaries ?? built.boundaries
        lock.unlock()
        return result
    }

    func displayOffset(forSourceOffset offset: Int) -> Int {
        let boundaries = boundaries()
        let displayLength = boundaries.count - 1
        guard displayLength > 0 else { return 0 }
        if offset <= 0 { return 0 }
        if offset >= source.utf16.count { return displayLength }
        // First display offset whose boundary reaches the source offset.
        var low = 0
        var high = displayLength
        while low < high {
            let middle = (low + high) / 2
            if boundaries[middle] < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    static func buildBoundaries(source: String, text: String, transform: StringTransform) -> (boundaries: [Int], exact: Bool) {
        let displayLength = text.utf16.count
        let sourceLength = source.utf16.count
        guard displayLength > 0 else { return ([0], sourceLength == 0) }
        var boundaries: [Int] = [0]
        boundaries.reserveCapacity(displayLength + 1)
        var sourceCursor = 0
        var lengths: [Character: Int] = [:]
        for character in source {
            let characterLength = character.utf16.count
            // These transforms only rewrite Han scalars; every other scalar
            // (ASCII, punctuation, emoji, combining marks) keeps its width, so
            // skip the per-character ICU call for them.
            let convertedLength: Int
            if Self.needsTransform(character) {
                if let cached = lengths[character] {
                    convertedLength = cached
                } else {
                    let piece = String(character)
                    let length = (piece.applyingTransform(transform, reverse: false) ?? piece).utf16.count
                    lengths[character] = length
                    convertedLength = length
                }
            } else {
                convertedLength = characterLength
            }
            if convertedLength > 0 {
                if convertedLength > 1 {
                    for _ in 1..<convertedLength { boundaries.append(sourceCursor) }
                }
                boundaries.append(sourceCursor + characterLength)
            } else if !boundaries.isEmpty {
                // Zero-width result: fold the source character into the previous boundary.
                boundaries[boundaries.count - 1] = sourceCursor + characterLength
            }
            sourceCursor += characterLength
        }
        if boundaries.count == displayLength + 1, boundaries.last == sourceLength {
            return (boundaries, true)
        }
        // Foundation changed the text length in a way that per-character
        // attribution cannot express (rare multi-character transforms). Fall
        // back to a monotone proportional map so anchors stay in range.
        var fallback = [Int](repeating: 0, count: displayLength + 1)
        for index in 0...displayLength {
            fallback[index] = sourceLength * index / displayLength
        }
        return (fallback, false)
    }

    private static func needsTransform(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.properties.isIdeographic }
    }
}

/// Converts chapter text for display.
public struct ReadingTextConverter: Sendable {
    public let mode: ReadingTextConversionMode

    public init(mode: ReadingTextConversionMode = .original) {
        self.mode = mode
    }

    /// Convenience for callers that only need the converted string.
    public static func convert(_ value: String, mode: ReadingTextConversionMode) -> String {
        ReadingTextConverter(mode: mode).convert(value).text
    }

    public func convert(_ value: String) -> ReadingTextConversionResult {
        guard let transform = mode.transform, !value.isEmpty else {
            return .identity(value, mode: mode)
        }
        // Convert line by line: ICU resolves ambiguous readings such as 著/着 from
        // surrounding words, and a whole-chapter transform keeps enough context.
        var converted = ""
        converted.reserveCapacity(value.utf16.count)
        let lines = value.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            if index > 0 { converted.append("\n") }
            guard !line.isEmpty else { continue }
            converted.append(line.applyingTransform(transform, reverse: false) ?? line)
        }
        guard converted != value else { return .identity(value, mode: mode) }
        let mapper = ReadingTextConversionMapper(source: value, text: converted, transform: transform)
        return ReadingTextConversionResult(mode: mode, source: value, text: converted, mapper: mapper)
    }
}

private extension NSLock {
    func locked<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
