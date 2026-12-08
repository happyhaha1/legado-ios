import Metal
import MetalKit
import UIKit

/// The reader's page turn: a Metal pass that draws the old page bending away and the new page
/// underneath it, on top of the page surface the reader already laid out.
///
/// One call animates one turn. The overlay carries the two whole-page images it is given (running
/// head, body and folio included) and nothing else, so the turn never animates the navigation bar,
/// the fixed system bars or a resized hierarchy: the caller passes what the page looked like
/// before and after the change.
///
/// The geometry is a spread's single physical leaf when `spreadGap` is non-nil — hinged at the
/// spine in the middle of the surface, its back printing the page that lands on the far side —
/// and a single sheet hinged at the outer edge otherwise. The gutter is not synthesized: both
/// images are sampled 1:1 through uniform UV rectangles, so whatever the reader drew between the
/// columns (a blank gutter, a spine shadow, the fold's background) turns with the paper exactly as
/// it was drawn.
///
/// Physics, shading and the inverse-mapping shader are adapted from Sheafs (see
/// ReaderCurlPhysics.swift and ReaderCurlShader.swift, MIT). The shader is compiled at runtime on
/// the device, so the app needs no Metal toolchain and no new dependency.
@MainActor
final class ReaderCurlAnimation {
    private init() {}

    /// Animates one page turn over `surface`, whose bounds the two images cover.
    ///
    /// - Parameters:
    ///   - surface: the page's own view (head, text and folio). The animation is drawn on top of
    ///     it and removed again; its subviews are not touched.
    ///   - from: the page as it looked before the change.
    ///   - to: the page as it looks after the change.
    ///   - spreadGap: the spread's gutter width when the page shows two columns, nil for a single
    ///     page. Non-nil hinges one physical leaf at the spine.
    ///   - forward: the direction of the turn (see ReaderTextView's `!reversed`).
    ///   - paper: the reading background, used for the paper the shader synthesizes (the margin
    ///     inside the bend, the shadow's ground) and behind the layer while it initializes.
    ///   - grabY: how far down the leaf the turn is held, 0 at the top and 1 at the bottom; the
    ///     corner of that side leads.
    ///   - key: the prepared page key, so an idle prewarm's atlases are reused; nil when the turn
    ///     could not be prepared (a chapter move captures its own snapshots).
    ///   - recording: what the caller measured while preparing; nil for a turn that could not be
    ///     prepared ahead of time.
    ///   - completion: called exactly once, when the new page is fully in place.
    static func animate(in surface: UIView, from: UIImage, to: UIImage, spreadGap: CGFloat?,
                        forward: Bool, paper: UIColor, grabY: CGFloat = 0.65,
                        key: ReaderCurlPageKey? = nil,
                        recording: ReaderCurlTurnRecording? = nil,
                        completion: @escaping () -> Void) {
        let bounds = CGRect(origin: .zero, size: surface.bounds.size)
        guard bounds.width >= 2, bounds.height >= 2, !surface.isHidden else {
            completion()
            return
        }
        // A reader that asked for less motion gets the new page at once.
        if UIAccessibility.isReduceMotionEnabled {
            completion()
            return
        }
        // Never stack turns on one surface: an older overlay finishes (and reveals the new state)
        // before a newer one starts.
        for case let overlay as ReaderCurlMetalView in surface.subviews {
            overlay.stopImmediately()
        }
        guard let turn = ReaderCurlTurn.begin(in: surface, from: from, to: to, spreadGap: spreadGap,
                                              forward: forward, paper: paper,
                                              depth: 2 * bounds.width,
                                              key: key, recording: recording) else {
            ReaderCurlFallback.crossfade(in: surface, from: from, paper: paper, completion: completion)
            return
        }
        // The tap turn is the same leaf, held where the caller asked, carried over on the spring.
        turn.held(at: grabY)
        turn.settle(landed: true, velocity: 2, completion: completion)
    }

    /// Builds and caches the atlases one prepared turn will need, on an idle main-queue turn. The
    /// upload is real work; doing it here keeps it off the first frame of the gesture.
    @discardableResult
    static func prepare(from: UIImage, to: UIImage, size: CGSize, scale: CGFloat,
                        spreadGap: CGFloat?, forward: Bool, paper: UIColor,
                        key: ReaderCurlPageKey) -> Bool {
        if ReaderCurlSceneCache.take(key) != nil { return true }
        guard size.width >= 2, size.height >= 2, let renderer = ReaderCurlGPU.shared() else {
            return false
        }
        let bounds = CGRect(origin: .zero, size: size)
        let layout = ReaderCurlLayout(bounds: bounds, spreadGap: spreadGap, forward: forward)
        guard let scene = ReaderCurlScene.make(layout: layout, from: from, to: to,
                                               forward: forward, paper: paper, grab: 0.65,
                                               scale: scale, renderer: renderer) else {
            return false
        }
        ReaderCurlSceneCache.put(key, scene)
        return true
    }

    /// Whether the atlases for this exact key are already resident.
    static func isPrepared(_ key: ReaderCurlPageKey) -> Bool {
        ReaderCurlSceneCache.take(key) != nil
    }
}

// MARK: - Layout

/// Where the turning leaf sits on the surface, in the surface's own points.
private struct ReaderCurlLayout: Equatable {
    let bounds: CGRect
    /// The leaf's bound edge: the spine in the middle for a spread, the outer edge for one page.
    let hinge: CGFloat
    /// +1 when the leaf extends to the right of the hinge, −1 when it extends to the left.
    let flip: CGFloat
    let leafWidth: CGFloat
    let leafHeight: CGFloat
    /// Whether the surface shows a spread's two columns rather than one page.
    let isSpread: Bool
    /// The half of the surface on the hinge's left and on its right; for a single page both are
    /// the whole surface, which is what the atlas holds.
    let leading: CGRect
    let trailing: CGRect

    init(bounds: CGRect, spreadGap: CGFloat?, forward: Bool) {
        self.bounds = bounds
        let gap = max(spreadGap ?? 0, 0)
        // A spread is two columns with a gutter between them; without enough room for two pages
        // the sheet falls back to a single page rather than turning a sliver.
        if spreadGap != nil, (bounds.width - gap) / 2 >= 24 {
            isSpread = true
            hinge = bounds.midX
            flip = forward ? 1 : -1
            leafWidth = bounds.width / 2
            leafHeight = bounds.height
            leading = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width / 2, height: bounds.height)
            trailing = CGRect(x: bounds.midX, y: bounds.minY, width: bounds.width / 2, height: bounds.height)
        } else {
            isSpread = false
            hinge = forward ? bounds.minX : bounds.maxX
            flip = forward ? 1 : -1
            leafWidth = bounds.width
            leafHeight = bounds.height
            leading = bounds
            trailing = bounds
        }
    }
}

// MARK: - Uniforms

/// What the shader needs, as plain floats in the order `CurlUniforms` in ReaderCurlShader.swift
/// lists them (all floats, so the two layouts agree byte for byte).
private struct ReaderCurlUniforms {
    var viewWidth: Float = 0, viewHeight: Float = 0, scale: Float = 1
    var leafX: Float = 0, leafY: Float = 0, leafWidth: Float = 0, leafHeight: Float = 0
    var hinge: Float = 0, flip: Float = 1
    var flat: Float = 0, radius: Float = 0, tilt: Float = 0, grabY: Float = 0
    var backMode: Float = 0
    var frontX: Float = 0, frontY: Float = 0, frontW: Float = 1, frontH: Float = 1, frontMirror: Float = 0
    var backX: Float = 0, backY: Float = 0, backW: Float = 1, backH: Float = 1, backMirror: Float = 0
    var under0X: Float = 0, under0Y: Float = 0, under0Width: Float = 0, under0Height: Float = 0, under0On: Float = 0
    var under1X: Float = 0, under1Y: Float = 0, under1Width: Float = 0, under1Height: Float = 0, under1On: Float = 0
    var under0UX: Float = 0, under0UY: Float = 0, under0UW: Float = 0, under0UH: Float = 0
    var under1UX: Float = 0, under1UY: Float = 0, under1UW: Float = 0, under1UH: Float = 0
    var paperR: Float = 1, paperG: Float = 1, paperB: Float = 1, isDark: Float = 0
    /// 0 draws the bend, 1 draws the old page exactly as it was, 2 the new page exactly as it will
    /// be. The endpoints are drawn straight from the atlas so a turn can never end on a leftover
    /// frame of the page it is replacing.
    var flatMode: Float = 0

    static let floatCount = 47
}

// MARK: - Scene

/// Everything one turn draws with: the leaf's frame, the atlas rectangles each face and underlay
/// sample, and the two whole-page textures. The curl changes every frame; none of this does.
private struct ReaderCurlScene {
    let layout: ReaderCurlLayout
    /// How far down the leaf the turn is held, 0 at the top and 1 at the bottom.
    let grab: CGFloat
    let front: MTLTexture
    let back: MTLTexture?
    let under0: MTLTexture?
    let under1: MTLTexture?
    let under0Window: CGRect
    let under1Window: CGRect
    let under0Rect: SIMD4<Float>
    let under1Rect: SIMD4<Float>
    let frontRect: SIMD4<Float>
    let frontMirror: Bool
    let backRect: SIMD4<Float>
    let backMirror: Bool
    /// 0 = ghost back (a sheet printed on one side), 1 = a printed back, 2 = blank paper.
    let backMode: Float
    let source: MTLTexture
    let destination: MTLTexture
    let paper: SIMD3<Float>
    let isDark: Bool

    static func make(layout: ReaderCurlLayout, from: UIImage, to: UIImage, forward: Bool,
                     paper: UIColor, grab: CGFloat, scale: CGFloat,
                     renderer: ReaderCurlRenderer) -> ReaderCurlScene? {
        let size = layout.bounds.size
        let resolved = paper.resolvedColor(with: UITraitCollection.current)
        guard let source = renderer.makeAtlas(from: from, size: size, scale: scale, paper: resolved),
              let destination = renderer.makeAtlas(from: to, size: size, scale: scale, paper: resolved),
              MemoryLayout<ReaderCurlUniforms>.stride == ReaderCurlUniforms.floatCount * MemoryLayout<Float>.stride
        else { return nil }
        var red: CGFloat = 1, green: CGFloat = 1, blue: CGFloat = 1, alpha: CGFloat = 1
        resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let paperRGB = SIMD3(Float(red), Float(green), Float(blue))
        let isDark = 0.2126 * red + 0.7152 * green + 0.0722 * blue < 0.5

        let leading = uv(layout.leading, in: layout.bounds)
        let trailing = uv(layout.trailing, in: layout.bounds)
        let whole = uv(layout.bounds, in: layout.bounds)
        if layout.isSpread {
            // A spread: one physical leaf, hinged at the spine. The page printed on its back is
            // the opposite page of the other image, read the right way round once it lands, so it
            // is sampled mirrored across the leaf. The old page lies under the leaf and the new
            // page under the far half, so the last frame is the whole new spread.
            if forward {
                // The right leaf turns left: its face is the old right page, its back the new left
                // page; under it the old left page, and under the far half the new right page.
                return ReaderCurlScene(layout: layout, grab: grab, front: source, back: destination,
                                       under0: source, under1: destination,
                                       under0Window: layout.leading, under1Window: layout.trailing,
                                       under0Rect: leading, under1Rect: trailing,
                                       frontRect: trailing, frontMirror: false,
                                       backRect: leading, backMirror: true, backMode: 1,
                                       source: source, destination: destination,
                                       paper: paperRGB, isDark: isDark)
            }
            // The left leaf turns right: its face is the old left page (mirrored, because the leaf
            // hangs off the other side of the hinge), its back the new right page; under it the
            // new left page, and under the far half the old right page.
            return ReaderCurlScene(layout: layout, grab: grab, front: source, back: destination,
                                   under0: destination, under1: source,
                                   under0Window: layout.leading, under1Window: layout.trailing,
                                   under0Rect: leading, under1Rect: trailing,
                                   frontRect: leading, frontMirror: true,
                                   backRect: trailing, backMirror: false, backMode: 1,
                                   source: source, destination: destination,
                                   paper: paperRGB, isDark: isDark)
        }
        // One page: the whole image is the leaf, and its back is the same page showing faintly
        // through the paper, because a one-sided sheet has nothing printed on the other side.
        return ReaderCurlScene(layout: layout, grab: grab, front: source, back: nil,
                               under0: destination, under1: nil,
                               under0Window: layout.bounds, under1Window: .zero,
                               under0Rect: whole, under1Rect: whole,
                               frontRect: whole, frontMirror: !forward,
                               backRect: whole, backMirror: false, backMode: 0,
                               source: source, destination: destination,
                               paper: paperRGB, isDark: isDark)
    }

    /// A rectangle in points as texture coordinates of the whole-page atlas.
    private static func uv(_ rect: CGRect, in bounds: CGRect) -> SIMD4<Float> {
        guard bounds.width > 0, bounds.height > 0 else { return SIMD4(0, 0, 1, 1) }
        return SIMD4(Float((rect.minX - bounds.minX) / bounds.width),
                     Float((rect.minY - bounds.minY) / bounds.height),
                     Float(rect.width / bounds.width),
                     Float(rect.height / bounds.height))
    }

    func uniforms(shape: ReaderCurlShape, tilt: CGFloat, grabY: CGFloat, viewSize: CGSize,
                  scale: CGFloat, flatMode: Float) -> ReaderCurlUniforms {
        var uniforms = ReaderCurlUniforms()
        uniforms.viewWidth = Float(viewSize.width)
        uniforms.viewHeight = Float(viewSize.height)
        uniforms.scale = Float(max(scale, 1))
        uniforms.leafX = Float(layout.bounds.minX)
        uniforms.leafY = Float(layout.bounds.minY)
        uniforms.leafWidth = Float(layout.leafWidth)
        uniforms.leafHeight = Float(layout.leafHeight)
        uniforms.hinge = Float(layout.hinge)
        uniforms.flip = Float(layout.flip)
        uniforms.flat = Float(shape.flat)
        uniforms.radius = Float(shape.radius)
        uniforms.tilt = Float(tilt)
        uniforms.grabY = Float(grabY * layout.leafHeight)
        uniforms.backMode = backMode
        uniforms.frontX = frontRect.x
        uniforms.frontY = frontRect.y
        uniforms.frontW = frontRect.z
        uniforms.frontH = frontRect.w
        uniforms.frontMirror = frontMirror ? 1 : 0
        uniforms.backX = backRect.x
        uniforms.backY = backRect.y
        uniforms.backW = backRect.z
        uniforms.backH = backRect.w
        uniforms.backMirror = backMirror ? 1 : 0
        uniforms.under0X = Float(under0Window.minX)
        uniforms.under0Y = Float(under0Window.minY)
        uniforms.under0Width = Float(under0Window.width)
        uniforms.under0Height = Float(under0Window.height)
        uniforms.under0On = under0 == nil ? 0 : 1
        uniforms.under1X = Float(under1Window.minX)
        uniforms.under1Y = Float(under1Window.minY)
        uniforms.under1Width = Float(under1Window.width)
        uniforms.under1Height = Float(under1Window.height)
        uniforms.under1On = under1 == nil ? 0 : 1
        uniforms.under0UX = under0Rect.x
        uniforms.under0UY = under0Rect.y
        uniforms.under0UW = under0Rect.z
        uniforms.under0UH = under0Rect.w
        uniforms.under1UX = under1Rect.x
        uniforms.under1UY = under1Rect.y
        uniforms.under1UW = under1Rect.z
        uniforms.under1UH = under1Rect.w
        uniforms.paperR = paper.x
        uniforms.paperG = paper.y
        uniforms.paperB = paper.z
        uniforms.isDark = isDark ? 1 : 0
        uniforms.flatMode = flatMode
        return uniforms
    }
}

// MARK: - The overlay

/// Draws one frame of the turn: one triangle over the whole surface, the pages beneath it, then
/// the bent leaf over them. Opaque, so it covers the pager while the turn is in flight.
private final class ReaderCurlMetalView: MTKView {
    private let renderer: ReaderCurlRenderer
    private let scene: ReaderCurlScene
    private let firstFrame = ReaderCurlFirstFrame()
    /// Set while a turn is being measured: the sampled turn's token and the gesture's input time.
    var metricsToken: Int?
    var inputUptime: CFTimeInterval?
    /// The leaf's shape and axis tilt for the frame about to be drawn.
    var shape: ReaderCurlShape
    var tilt: CGFloat = 0

    /// The row of the leaf the turn is held by, in leaf points: the curl's axis passes through it.
    var grabY: CGFloat
    /// 0 draws the bend, 1 the old page as it was, 2 the new page as it will be.
    var flatMode: Float = 1
    /// Called when the view is laid out at a size it was not made for, or leaves its surface: the
    /// turn can no longer be drawn where it was captured and has to end.
    var onStop: (() -> Void)?
    private var madeForSize: CGSize
    private var askedForFirstFrame = false

    init(frame: CGRect, renderer: ReaderCurlRenderer, scene: ReaderCurlScene) {
        self.renderer = renderer
        self.scene = scene
        self.shape = ReaderCurlShape.solve(amount: 0, width: scene.layout.leafWidth)
        self.grabY = scene.grab
        self.madeForSize = frame.size
        super.init(frame: frame, device: renderer.device)
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        isOpaque = false
        // Paused: the display link draws, so nothing reaches the screen unless a frame is asked
        // for. The pass still clears to the paper colour, so a pixel the shader misses is paper.
        isPaused = true
        enableSetNeedsDisplay = false
        autoResizeDrawable = true
        isUserInteractionEnabled = false
        // Clear, not paper: until the first drawable exists the layer shows nothing and the old
        // page the caller covered with stays visible, so no frame can flash the clear colour.
        backgroundColor = .clear
        layer.isOpaque = false
        // Present through the standard CATransaction rather than on the GPU's own clock: the
        // leaf's last frame and the page it uncovers have to reach the screen in one commit, or
        // the leaf lifts over a page TextKit has not painted yet.
        (layer as? CAMetalLayer)?.presentsWithTransaction = true
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// True once a frame this view drew has reached the screen.
    var hasPresentedFrame: Bool { firstFrame.isPresented }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = traitCollection.displayScale
        if contentScaleFactor != scale { contentScaleFactor = scale }
        if abs(bounds.width - madeForSize.width) > 0.25 || abs(bounds.height - madeForSize.height) > 0.25 {
            onStop?()
        }
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        if newSuperview == nil { onStop?() }
    }

    func stopImmediately() { onStop?() }

    override func draw(_ rect: CGRect) {
        guard let drawable = currentDrawable, let pass = currentRenderPassDescriptor,
              let buffer = renderer.queue.makeCommandBuffer() else { return }
        let paper = scene.paper
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(paper.x), green: Double(paper.y),
                                                           blue: Double(paper.z), alpha: 1)
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var uniforms = scene.uniforms(shape: shape, tilt: tilt, grabY: grabY, viewSize: bounds.size,
                                      scale: contentScaleFactor, flatMode: flatMode)
        encoder.setRenderPipelineState(renderer.pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ReaderCurlUniforms>.stride, index: 0)
        encoder.setFragmentTexture(scene.front, index: 0)
        encoder.setFragmentTexture(scene.back ?? renderer.blank, index: 1)
        encoder.setFragmentTexture(scene.under0 ?? renderer.blank, index: 2)
        encoder.setFragmentTexture(scene.under1 ?? renderer.blank, index: 3)
        encoder.setFragmentTexture(flatMode == 2 ? scene.destination : scene.source, index: 4)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        let isFirstDrawnFrame = !askedForFirstFrame
        askedForFirstFrame = true
        let token = metricsToken
        let input = inputUptime
        let reachedScreen = firstFrame
        // Presentation, not GPU completion, is when the pixels reach the screen. Every drawable
        // is measured (drag and settle both draw here); the handler is the only per-frame cost.
        // The simulator's Metal does not expose presentation timing at all, so its turns record
        // an honestly unavailable interval instead of a CPU-clock guess.
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { presented in
            reachedScreen.markPresented()
            if isFirstDrawnFrame, ReaderCurlDiagnostics.shared.enabled {
                let time = presented.presentedTime
                let latency: CFTimeInterval? = time.isFinite && time > 0
                    ? input.map { max(0, time - $0) } : nil
                ReaderCurlDiagnostics.shared.reportPresented(firstFrameLatency: latency)
            }
            if let token {
                ReaderCurlMetrics.shared.recordPresentation(token: token,
                                                           presentedTime: presented.presentedTime)
            }
        }
        #endif
        if ReaderCurlDiagnostics.shared.enabled {
            buffer.addCompletedHandler { completed in
                guard completed.status == .error else { return }
                ReaderCurlDiagnostics.shared.reportError(
                    completed.status, error: completed.error?.localizedDescription
                )
            }
        }
        if (layer as? CAMetalLayer)?.presentsWithTransaction == true {
            // A layer presenting with the transaction owns presentation: handing the drawable to
            // the command buffer as well would present it twice. The wait returns as soon as the
            // buffer is enqueued, so the frame still joins the next commit.
            buffer.commit()
            buffer.waitUntilScheduled()
            drawable.present()
        } else {
            buffer.present(drawable)
            buffer.commit()
        }
    }
}

/// One-shot flag for "a frame reached the screen", set from the drawable's presentation handler.
private final class ReaderCurlFirstFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var presented = false

    func markPresented() {
        lock.lock()
        presented = true
        lock.unlock()
    }

    var isPresented: Bool {
        lock.lock()
        defer { lock.unlock() }
        return presented
    }
}

/// Proof for the UI diagnostics runs: with `-uiCurlDiagnostics`, the first frame that reaches the
/// screen logs once — `CURL_RENDER_READY status=presented` with the input-to-first-present
/// latency when the caller measured one — so `log show --predicate 'eventMessage CONTAINS
/// "CURL_RENDER"'` shows the pixels were actually presented, not merely that the GPU finished.
/// An errored command buffer logs `CURL_RENDER_ERROR`. Without the flag nothing is logged.
private final class ReaderCurlDiagnostics: @unchecked Sendable {
    static let shared = ReaderCurlDiagnostics()

    let enabled = ProcessInfo.processInfo.arguments.contains("-uiCurlDiagnostics")
    private let lock = NSLock()
    private var reported = false

    func reportPresented(firstFrameLatency: CFTimeInterval?) {
        guard enabled else { return }
        lock.lock()
        let first = !reported
        reported = true
        lock.unlock()
        guard first else { return }
        if let firstFrameLatency, firstFrameLatency.isFinite {
            NSLog("CURL_RENDER_READY status=presented firstFrameMs=%.1f", firstFrameLatency * 1000)
        } else {
            NSLog("CURL_RENDER_READY status=presented")
        }
    }

    func reportError(_ status: MTLCommandBufferStatus, error: String?) {
        guard enabled else { return }
        NSLog("CURL_RENDER_ERROR status=%@ error=%@", status.name, error ?? "none")
    }
}

private extension MTLCommandBufferStatus {
    var name: String {
        switch self {
        case .notEnqueued: return "notEnqueued"
        case .enqueued: return "enqueued"
        case .committed: return "committed"
        case .scheduled: return "scheduled"
        case .completed: return "completed"
        case .error: return "error"
        default: return "status(\(rawValue))"
        }
    }
}

// MARK: - Device resources

/// The Metal resources one device needs: the command queue, the compiled pipeline and a blank
/// texture. Built once per process (the shader compiles once) and reused by every turn.
private final class ReaderCurlRenderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let blank: MTLTexture

    private init(device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState, blank: MTLTexture) {
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.blank = blank
    }

    static func make() -> ReaderCurlRenderer? {
        guard let device = MTLCreateSystemDefaultDevice() else {
            report("no Metal device")
            return nil
        }
        guard let queue = device.makeCommandQueue() else {
            report("no command queue")
            return nil
        }
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: ReaderCurlShader.source, options: nil)
        } catch {
            report("shader failed to compile", error)
            return nil
        }
        guard let vertex = library.makeFunction(name: "curlVertex"),
              let fragment = library.makeFunction(name: "curlFragment") else {
            report("shader entry points missing")
            return nil
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline: MTLRenderPipelineState
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            report("pipeline failed to build", error)
            return nil
        }
        let blankDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1,
                                                                      height: 1, mipmapped: false)
        blankDescriptor.usage = .shaderRead
        guard let blank = device.makeTexture(descriptor: blankDescriptor) else {
            report("no blank texture")
            return nil
        }
        var white: UInt32 = 0xFFFF_FFFF
        blank.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white, bytesPerRow: 4)
        return ReaderCurlRenderer(device: device, queue: queue, pipeline: pipeline, blank: blank)
    }

    /// The whole page as a texture in the atlas's own pixel grid.
    ///
    /// An opaque sRGB page whose pixels already match the atlas is uploaded as it is: the image a
    /// turn is given is the page the reader already rendered, so re-rasterizing it would only copy
    /// its pixels. Anything else — transparency that has to sit on the paper, a colour space that
    /// would need matching, a size that would need resampling — is drawn over the paper instead,
    /// so a turn never samples uninitialized pixels and never shows black.
    func makeAtlas(from image: UIImage, size: CGSize, scale: CGFloat, paper: UIColor) -> MTLTexture? {
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        if let texture = upload(image, width: width, height: height) { return texture }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue |
                                          CGBitmapInfo.byteOrder32Little.rawValue)
        else {
            Self.report("no bitmap context for the page")
            return nil
        }
        context.setFillColor(paper.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // UIKit draws y-down; row 0 of the bitmap is the top of the page, which is v = 0 in the
        // shader. The page fills the whole texture, so it covers the drawable exactly.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / max(size.width, 1), y: -CGFloat(height) / max(size.height, 1))
        UIGraphicsPushContext(context)
        image.draw(in: CGRect(origin: .zero, size: size))
        UIGraphicsPopContext()
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor), let data = context.data else {
            Self.report("no texture for the page")
            return nil
        }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: data, bytesPerRow: context.bytesPerRow)
        return texture
    }

    /// Uploads a page that is already exactly the atlas: same pixel grid, opaque, sRGB. The bytes
    /// go through as they are (`SRGB: false`, like the rasterized path), so the texture holds the
    /// same sRGB-encoded values either way and the two paths cannot differ in colour.
    private func upload(_ source: UIImage, width: Int, height: Int) -> MTLTexture? {
        guard source.imageOrientation == .up, let image = source.cgImage,
              image.width == width, image.height == height,
              image.colorSpace?.name == CGColorSpace.sRGB, isOpaque(image.alphaInfo)
        else { return nil }
        let options: [MTKTextureLoader.Option: Any] = [
            .origin: MTKTextureLoader.Origin.topLeft,
            .SRGB: false,
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue)
        ]
        return try? MTKTextureLoader(device: device).newTexture(cgImage: image, options: options)
    }

    private func isOpaque(_ alpha: CGImageAlphaInfo) -> Bool {
        switch alpha {
        case .none, .noneSkipFirst, .noneSkipLast: return true
        default: return false
        }
    }

    private static func report(_ message: String, _ error: (any Error)? = nil) {
        #if DEBUG
        if let error {
            NSLog("CURL_METAL_ERROR %@: %@", message, String(describing: error))
        } else {
            NSLog("CURL_METAL_ERROR %@", message)
        }
        #endif
    }
}

/// The process-wide renderer. A failed build is remembered, so a device without Metal does not
/// recompile (or reprint) the shader on every turn.
@MainActor
private enum ReaderCurlGPU {
    private static var renderer: ReaderCurlRenderer?
    private static var attempted = false

    static func shared() -> ReaderCurlRenderer? {
        if !attempted {
            attempted = true
            renderer = ReaderCurlRenderer.make()
        }
        return renderer
    }
}

/// Bounded store of the atlases the last few prepared turns draw from, so a tap or drag over an
/// idle-prewarmed page reuses its textures instead of uploading both whole-page images again.

@MainActor
private enum ReaderCurlSceneCache {
    private static let limit = 3
    private static var entries: [ReaderCurlPageKey: ReaderCurlScene] = [:]
    private static var order: [ReaderCurlPageKey] = []

    static func take(_ key: ReaderCurlPageKey) -> ReaderCurlScene? { entries[key] }

    static func put(_ key: ReaderCurlPageKey, _ scene: ReaderCurlScene) {
        if entries[key] == nil { order.append(key) }
        entries[key] = scene
        while order.count > limit {
            entries.removeValue(forKey: order.removeFirst())
        }
    }

    /// Forgets one store's atlases when its reader goes away, leaving other readers' alone.
    static func removeAll(renderer: Int) {
        for key in order where key.renderer == renderer {
            entries.removeValue(forKey: key)
        }
        order.removeAll { $0.renderer == renderer }
    }

    static func clear() {
        entries.removeAll()
        order.removeAll()
    }
}
// MARK: - One turn

/// A turn the reader drives by hand, and the one a tap runs on: the overlay goes up at once with
/// the old page, `track` holds the leaf where the finger has carried it, and `settle` either lands
/// it on the new page or lets it fall back, on the spring, calling back exactly once.
@MainActor
final class ReaderCurlTurn {
    private let surface: UIView
    private let renderer: ReaderCurlRenderer
    private let scene: ReaderCurlScene
    private let layout: ReaderCurlLayout
    private let from: UIImage
    private let paper: UIColor

    private var overlay: ReaderCurlMetalView?
    /// The old page held under the overlay until the first frame it draws is on screen: the caller
    /// drops its own cover as soon as `begin` returns, and nothing may show through while the
    /// drawable initializes.
    private var cover: UIImageView?
    private var link: CADisplayLink?
    private var spring = ReaderCurlSpring(value: 0, velocity: 0, target: 1)
    private var lastTick: CFTimeInterval = 0
    private var elapsed: CFTimeInterval = 0
    /// The finger's row on the leaf, and how far it has turned the leaf: 0 still on its page,
    /// 1 landed on the other side.
    private var grab: CGFloat = 0.65
    private var amount: CGFloat = 0
    private var pendingCompletion: (() -> Void)?
    private var finished = false
    /// Measurement for this turn: the sampled token, the display cadence it is scored against, the
    /// frame the finger arrived on, and the frames it drew.
    private let metricsToken: Int
    private let frameTargetFPS: Int
    private let inputUptime: CFTimeInterval?
    private var frames = 0
    private var lateFrames = 0
    /// Frames the settled page stays on the surface after `finish` drew it. The frame the pager
    /// jumps on is painted by TextKit's tiled backing store over the next commits; lifting the
    /// leaf in the same commit would show the band it just uncovered before its glyphs land.
    private static let settledHoldFrames = 2
    private var holdLink: CADisplayLink?
    private var heldFrames = 0

    private init(surface: UIView, renderer: ReaderCurlRenderer, scene: ReaderCurlScene,
                 from: UIImage, paper: UIColor, metricsToken: Int, frameTargetFPS: Int,
                 inputUptime: CFTimeInterval?) {
        self.surface = surface
        self.renderer = renderer
        self.scene = scene
        self.layout = scene.layout
        self.from = from
        self.paper = paper
        self.metricsToken = metricsToken
        self.frameTargetFPS = frameTargetFPS
        self.inputUptime = inputUptime
    }

    /// Starts a hand-driven turn over `surface`, or nil when it cannot be drawn at all (no Metal,
    /// no shader, Reduce Motion, a hidden or empty surface): the caller then switches the page
    /// outright. The overlay is up, and its first frame — the old page, exactly — is drawn before
    /// this returns, so whatever the caller showed behind it can go the moment it returns.
    ///
    /// `depth` is the distance the finger carries the free edge, `2 * leafWidth`; it has to be
    /// positive. The geometry itself comes from the surface, because the amount tracked is already
    /// normalised: 0 with the leaf on its page, 1 with it landed.
    static func begin(in surface: UIView, from: UIImage, to: UIImage, spreadGap: CGFloat?,
                      forward: Bool, paper: UIColor, depth: CGFloat,
                      key: ReaderCurlPageKey? = nil,
                      recording: ReaderCurlTurnRecording? = nil) -> ReaderCurlTurn? {
        let bounds = CGRect(origin: .zero, size: surface.bounds.size)
        guard depth > 0, depth.isFinite, bounds.width >= 2, bounds.height >= 2, !surface.isHidden,
              !UIAccessibility.isReduceMotionEnabled, let renderer = ReaderCurlGPU.shared() else {
            return nil
        }
        // A turn already on this surface ends on the page it settled on before another starts.
        for case let older as ReaderCurlMetalView in surface.subviews {
            older.stopImmediately()
        }
        let layout = ReaderCurlLayout(bounds: bounds, spreadGap: spreadGap, forward: forward)
        let scene: ReaderCurlScene
        var usedCache = false
        if let key, let cached = ReaderCurlSceneCache.take(key) {
            scene = cached
            usedCache = true
        } else {
            guard let made = ReaderCurlScene.make(layout: layout, from: from, to: to,
                                                  forward: forward, paper: paper, grab: 0.65,
                                                  scale: surface.traitCollection.displayScale,
                                                  renderer: renderer) else { return nil }
            scene = made
            if let key { ReaderCurlSceneCache.put(key, scene) }
        }
        let measured = recording ?? ReaderCurlTurnRecording(
            category: key == nil ? .crossChapter : (usedCache ? .warm : .cold),
            forward: forward,
            cacheHit: usedCache,
            snapshotMilliseconds: 0,
            textureMilliseconds: 0,
            inputUptime: nil
        )
        let token = ReaderCurlMetrics.shared.begin(measured)
        let turn = ReaderCurlTurn(surface: surface, renderer: renderer, scene: scene, from: from,
                                  paper: paper, metricsToken: token,
                                  frameTargetFPS: ReaderCurlDisplay.frameTargetFPS,
                                  inputUptime: measured.inputUptime)
        turn.show()
        return turn
    }

    /// Drops the retained atlases and the once-a-page settings that no longer apply.
    static func clearCache() { ReaderCurlSceneCache.clear() }

    /// Drops one reader's retained atlases when that reader goes away.
    static func clearCache(for renderer: Int) {
        ReaderCurlSceneCache.removeAll(renderer: renderer)
    }

    /// The row of the leaf the turn is held by, before a finger has moved it: the tap turn keeps
    /// the row its caller asked for.
    func held(at grabY: CGFloat) {
        guard !finished else { return }
        grab = min(max(grabY, 0), 1)
        draw()
    }

    /// Holds the leaf at `amount` (0 on its page, 1 landed) with its axis through `grabY` (0 the
    /// top of the leaf, 1 the bottom). Nothing moves on its own until `settle`.
    func track(amount: CGFloat, grabY: CGFloat) {
        // A leaf that is already falling, or has landed, is not the finger's any more.
        guard !finished, link == nil, overlay != nil else { return }
        self.amount = min(max(amount, 0), 1)
        grab = min(max(grabY, 0), 1)
        draw()
    }

    /// Lets the leaf go at `velocity` amounts per second: it lands on the new page, or falls back
    /// onto the one it came from, and `completion` is called once, after the surface has been
    /// handed back on the page the leaf settled on.
    func settle(landed: Bool, velocity: CGFloat, completion: @escaping () -> Void) {
        guard !finished, overlay != nil else {
            completion()
            return
        }
        if let pending = pendingCompletion {
            // Asked to settle twice: both callers hear about the one landing.
            pendingCompletion = {
                pending()
                completion()
            }
            return
        }
        pendingCompletion = completion
        // The finger's own pace carries into the fall, damped so a flick cannot overshoot the page.
        let pace = Double(min(max(velocity, -8), 8))
        spring = ReaderCurlSpring(value: Double(amount), velocity: pace, target: landed ? 1 : 0)
        lastTick = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Takes the turn off the surface at once, on whatever page the caller has put there.
    func cancelImmediately() {
        let completion = pendingCompletion
        pendingCompletion = nil
        if !finished {
            finished = true
            ReaderCurlMetrics.shared.end(token: metricsToken, schedulerFrames: frames,
                                         schedulerLateFrames: lateFrames,
                                         frameTargetFPS: frameTargetFPS, landed: false)
            link?.invalidate()
            link = nil
        }
        // A settled turn may still be holding its last frame: the caller is about to put another
        // page in place, so the leaf goes now instead of when the hold runs out.
        dismiss()
        completion?()
    }

    private func show() {
        let overlay = ReaderCurlMetalView(frame: layout.bounds, renderer: renderer, scene: scene)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.onStop = { [weak self] in self?.abandon() }
        overlay.metricsToken = metricsToken
        overlay.inputUptime = inputUptime
        self.overlay = overlay

        let cover = UIImageView(image: from)
        cover.frame = layout.bounds
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.contentMode = .scaleToFill
        cover.isOpaque = true
        cover.backgroundColor = paper
        cover.isUserInteractionEnabled = false
        surface.addSubview(cover)
        surface.addSubview(overlay)
        self.cover = cover

        overlay.layoutIfNeeded()
        draw()
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard !finished else { return }
        let raw = link.timestamp - lastTick
        lastTick = link.timestamp
        frames &+= 1
        // A frame that arrives well after its neighbour was a visible hitch: one frame is a
        // dropped frame at 60 Hz and two at 120.
        if raw > ReaderCurlDisplay.frameInterval * 1.5 { lateFrames &+= 1 }
        // A dropped frame or a first tick before the link's clock must not jump the paper; the
        // spring is stepped in closed form, so a bounded step is all it needs.
        let dt = min(max(raw, 1.0 / 240.0), 1.0 / 30.0)
        elapsed += dt
        spring.step(dt)
        let target = spring.target
        let overshot = (target >= 1 && spring.value >= 1) || (target <= 0 && spring.value <= 0)
        if spring.isSettled || overshot || elapsed > 1.4 {
            finish(landed: target >= 1)
            return
        }
        amount = CGFloat(min(max(spring.value, 0), 1))
        draw()
    }

    private func draw() {
        guard let overlay else { return }
        overlay.shape = ReaderCurlShape.solve(amount: amount, width: layout.leafWidth)
        overlay.grabY = grab
        overlay.tilt = ReaderCurlShape.tilt(amount: amount, grab: grab, flat: overlay.shape.flat,
                                            height: layout.leafHeight)
        overlay.flatMode = amount <= 0.0005 ? 1 : (amount >= 0.9995 ? 2 : 0)
        overlay.draw()
        if overlay.hasPresentedFrame {
            cover?.removeFromSuperview()
            cover = nil
        }
    }

    /// Ends the turn on the page it settled on. The overlay's last frame is that page outright, so
    /// it can never be lifted on a half-bent leaf. The caller runs with the leaf still covering the
    /// surface, and the leaf stays up for a couple of display frames after it, so the page it hands
    /// over has its glyphs painted before anything is uncovered.
    private func finish(landed: Bool) {
        guard !finished else { return }
        finished = true
        ReaderCurlMetrics.shared.end(token: metricsToken, schedulerFrames: frames,
                                     schedulerLateFrames: lateFrames,
                                     frameTargetFPS: frameTargetFPS, landed: landed)
        link?.invalidate()
        link = nil
        amount = landed ? 1 : 0
        draw()
        let completion = pendingCompletion
        pendingCompletion = nil
        overlay?.onStop = nil
        completion?()
        holdSettledFrame()
    }

    /// Keeps the frame `finish` just drew on screen for a couple of display frames. The caller has
    /// already put the destination page in the pager by now, so the leaf is only covering the
    /// paint that follows it.
    private func holdSettledFrame() {
        guard overlay != nil, holdLink == nil else { return }
        heldFrames = Self.settledHoldFrames
        let link = CADisplayLink(target: self, selector: #selector(holdTick(_:)))
        link.add(to: .main, forMode: .common)
        holdLink = link
    }

    @objc private func holdTick(_ link: CADisplayLink) {
        heldFrames -= 1
        guard heldFrames <= 0 else { return }
        dismiss()
    }

    /// Takes the leaf and its cover off the surface. Whatever the surface has repainted with in
    /// the meantime is what the reader sees from here on.
    private func dismiss() {
        holdLink?.invalidate()
        holdLink = nil
        heldFrames = 0
        overlay?.onStop = nil
        cover?.removeFromSuperview()
        cover = nil
        overlay?.removeFromSuperview()
        overlay = nil
    }

    /// The surface moved out from under the captured leaf, or the overlay left it: end the turn
    /// where it was heading, or back on its own page while a finger still holds it.
    private func abandon() {
        guard !finished else { return }
        finish(landed: link != nil && spring.target >= 1)
    }
}

// MARK: - Fallback

/// Metal is unavailable or the shader would not build. The turn becomes a crossfade of the old
/// page over the new one: never the system's vertical curl, never an assertion, never a crash.
@MainActor
private enum ReaderCurlFallback {
    static func crossfade(in surface: UIView, from: UIImage, paper: UIColor, completion: @escaping () -> Void) {
        let cover = UIImageView(image: from)
        cover.frame = surface.bounds
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.contentMode = .scaleToFill
        cover.isOpaque = true
        cover.backgroundColor = paper
        cover.isUserInteractionEnabled = false
        surface.addSubview(cover)
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut], animations: {
            cover.alpha = 0
        }, completion: { _ in
            cover.removeFromSuperview()
            completion()
        })
    }
}

