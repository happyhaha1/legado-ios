import CommonCrypto
import CryptoKit
import Foundation
import JavaScriptCore
import Security
import zlib

/// Hosts the Java/Rhino interoperability surface used by bundled `jsLib` scripts.
///
/// The installer exposes a deliberately small, allowlisted set of `java.*`,
/// `javax.*` and `android.*` classes backed by Swift/Foundation/CommonCrypto.
/// Nothing here touches the file system, processes or reflection; only the
/// in-memory stream, crypto, math and HTTP classes required by Legado scripts
/// are visible through `Packages`.
enum JavaRuntimeCompatibility {
    static let defaultMaximumBytes = 2 * 1_024 * 1_024

    /// Installs the Java compatibility globals (`Packages`, `JavaImporter`) and
    /// the native helper functions they depend on.
    ///
    /// - Parameters:
    ///   - context: JavaScript context that will evaluate the book source `jsLib`.
    ///   - maximumBytes: Upper bound applied to crypto, gzip and byte-array work,
    ///     mirroring the evaluator's historical result cap.
    ///   - request: Executes an HTTP request. Parameters are the method, the URL,
    ///     the raw request body (nil when no body was written), request headers and
    ///     the timeout in seconds.
    static func install(
        in context: JSContext,
        maximumBytes: Int = JavaRuntimeCompatibility.defaultMaximumBytes,
        request: @escaping (String, String, Data?, [String: String], Double) throws -> HTTPResponse
    ) {
        let bridge = JavaRuntimeBridge(maximumBytes: max(maximumBytes, 1), request: request)
        bridge.install(in: context)
    }
}

// MARK: - Bridge

private final class JavaRuntimeBridge {
    let maximumBytes: Int
    private let request: (String, String, Data?, [String: String], Double) throws -> HTTPResponse

    init(maximumBytes: Int, request: @escaping (String, String, Data?, [String: String], Double) throws -> HTTPResponse) {
        self.maximumBytes = maximumBytes
        self.request = request
    }

    func install(in context: JSContext) {
        let utf8Bytes: @convention(block) (Any?) -> Any? = { [self] value in
            guard let text = value as? String else { return nil }
            return Self.signed(bytes: Array(text.utf8))
        }
        let latin1Bytes: @convention(block) (Any?) -> Any? = { [self] value in
            guard let text = value as? String else { return nil }
            return self.encodeLatin1(text)
        }
        let stringFromUTF8: @convention(block) (Any?) -> Any? = { [self] value in
            guard let bytes = self.byteArray(value) else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }
        let stringFromLatin1: @convention(block) (Any?) -> Any? = { [self] value in
            guard let bytes = self.byteArray(value) else { return nil }
            return String(data: Data(bytes), encoding: .isoLatin1)
        }
        let aesCBC: @convention(block) (Any?, Any?, Any?, Any?, Any?) -> Any? = {
            [self] operationValue, keyValue, ivValue, dataValue, paddingValue in
            guard let operation = self.integer(operationValue),
                  let key = self.byteArray(keyValue),
                  let data = self.byteArray(dataValue),
                  let padding = self.integer(paddingValue) else { return nil }
            let iv = self.byteArray(ivValue)
            guard iv == nil || iv?.count == Int(kCCBlockSizeAES128) else { return nil }
            guard let output = self.aesCBC(
                operation: operation,
                key: key,
                iv: iv,
                input: data,
                padding: padding != 0
            ) else { return nil }
            return Self.signed(bytes: output)
        }
        let base64Encode: @convention(block) (Any?) -> Any? = { [self] value in
            guard let bytes = self.byteArray(value) else { return nil }
            return Data(bytes).base64EncodedString()
        }
        let base64Decode: @convention(block) (Any?) -> Any? = { [self] value in
            guard let text = value as? String,
                  let data = Data(base64Encoded: text, options: []) else { return nil }
            return Self.signed(data: data)
        }
        let hexEncode: @convention(block) (Any?) -> Any? = { [self] value in
            guard let bytes = self.byteArray(value) else { return nil }
            var text = ""
            text.reserveCapacity(bytes.count * 2)
            for byte in bytes {
                text.append(String(format: "%02X", byte))
            }
            return text
        }
        let hmac: @convention(block) (Any?, Any?, Any?) -> Any? = { [self] algorithmValue, keyValue, dataValue in
            let algorithm = self.text(algorithmValue)
            guard let key = self.byteArray(keyValue),
                  let data = self.byteArray(dataValue),
                  let output = self.hmac(algorithm: algorithm, key: key, input: data) else { return nil }
            return Self.signed(bytes: output)
        }
        let digest: @convention(block) (Any?, Any?) -> Any? = { [self] algorithmValue, dataValue in
            let algorithm = self.text(algorithmValue)
            guard let data = self.byteArray(dataValue),
                  let output = self.digest(algorithm: algorithm, input: data) else { return nil }
            return Self.signed(bytes: output)
        }
        let randomBytes: @convention(block) (Any?) -> Any? = { [self] countValue in
            guard let count = self.integer(countValue),
                  let bytes = self.randomBytes(count) else { return nil }
            return Self.signed(bytes: bytes)
        }
        let gzipCompress: @convention(block) (Any?) -> Any? = { [self] value in
            guard let bytes = self.byteArray(value),
                  let output = self.gzipCompress(bytes) else { return nil }
            return Self.signed(bytes: output)
        }
        let gzipDecompress: @convention(block) (Any?) -> Any? = { [self] value in
            guard let bytes = self.byteArray(value),
                  let output = self.gzipDecompress(bytes) else { return nil }
            return Self.signed(bytes: output)
        }
        let httpRequest: @convention(block) (Any?, Any?, Any?, Any?, Any?) -> Any? = {
            [self] methodValue, urlValue, bodyValue, headersValue, timeoutValue in
            let method = self.text(methodValue)
            let url = self.text(urlValue)
            guard !method.isEmpty, !url.isEmpty else {
                return ["error": "IllegalArgumentException: request requires a method and URL"]
            }
            return self.perform(method: method, url: url, body: bodyValue, headers: headersValue, timeout: timeoutValue)
        }
        let formURLEncode: @convention(block) (Any?, Any?) -> Any? = { [self] value, charsetValue in
            guard let text = value as? String else { return nil }
            return self.formURLEncode(text, charset: self.text(charsetValue))
        }

        let natives: [(String, Any)] = [
            ("__legadoUTF8Bytes", utf8Bytes),
            ("__legadoBytesFromLatin1", latin1Bytes),
            ("__legadoStringFromUTF8", stringFromUTF8),
            ("__legadoStringFromLatin1", stringFromLatin1),
            ("__legadoAESCBC", aesCBC),
            ("__legadoAES", aesCBC),
            ("__legadoBase64Encode", base64Encode),
            ("__legadoBase64Decode", base64Decode),
            ("__legadoHexEncode", hexEncode),
            ("__legadoHmac", hmac),
            ("__legadoDigest", digest),
            ("__legadoRandomBytes", randomBytes),
            ("__legadoGzipCompress", gzipCompress),
            ("__legadoGzipDecompress", gzipDecompress),
            ("__legadoHTTPRequest", httpRequest),
            ("__legadoFormURLEncode", formURLEncode),
        ]
        for (name, block) in natives {
            context.setObject(block, forKeyedSubscript: name as NSString)
        }
        context.setObject(maximumBytes, forKeyedSubscript: "__legadoMaximumBytes" as NSString)
        _ = context.evaluateScript(Self.bootstrapScript)
    }

    // MARK: - Conversions

    private func text(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return String(describing: value)
    }

    private func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let number = value as? Int { return number }
        if let string = value as? String { return Int(string) }
        if let string = value as? NSString { return Int(string as String) }
        return nil
    }

    private func byteArray(_ value: Any?) -> [UInt8]? {
        guard let value, !(value is NSNull) else { return nil }
        if let data = value as? Data { return [UInt8](data) }
        if let number = value as? NSNumber { return [UInt8(truncatingIfNeeded: number.intValue)] }
        let items: [Any]
        if let array = value as? [Any] {
            items = array
        } else if let array = value as? NSArray {
            items = array.map { $0 }
        } else if let array = value as? [Int] {
            items = array.map { $0 as Any }
        } else {
            return nil
        }
        var result: [UInt8] = []
        result.reserveCapacity(items.count)
        for item in items {
            if let number = item as? NSNumber {
                result.append(UInt8(truncatingIfNeeded: number.intValue))
            } else if let string = item as? String, let parsed = Int(string) {
                result.append(UInt8(truncatingIfNeeded: parsed))
            } else if let value = item as? Int {
                result.append(UInt8(truncatingIfNeeded: value))
            } else {
                return nil
            }
        }
        return result
    }

    private func headerMap(_ value: Any?) -> [String: String] {
        guard let dictionary = value as? [String: Any] else {
            if let dictionary = value as? [AnyHashable: Any] {
                var result: [String: String] = [:]
                for (key, item) in dictionary {
                    result[text(key)] = text(item)
                }
                return result
            }
            return [:]
        }
        var result: [String: String] = [:]
        result.reserveCapacity(dictionary.count)
        for (key, item) in dictionary {
            result[key] = text(item)
        }
        return result
    }

    private static func signed(bytes: [UInt8]) -> [Int] {
        bytes.map { Int(Int8(bitPattern: $0)) }
    }

    private static func signed(data: Data) -> [Int] {
        data.map { Int(Int8(bitPattern: $0)) }
    }

    // MARK: - Strings

    private func encodeLatin1(_ text: String) -> [Int] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            bytes.append(scalar.value <= 0xFF ? UInt8(scalar.value) : 0x3F)
        }
        return Self.signed(bytes: bytes)
    }

    // MARK: - Crypto

    private func aesCBC(operation: Int, key: [UInt8], iv: [UInt8]?, input: [UInt8], padding: Bool) -> [UInt8]? {
        guard operation == 1 || operation == 2,
              [16, 24, 32].contains(key.count),
              iv == nil || iv?.count == Int(kCCBlockSizeAES128),
              input.count <= maximumBytes else { return nil }
        if !padding, input.count % Int(kCCBlockSizeAES128) != 0 { return nil }
        let capacity = input.count + Int(kCCBlockSizeAES128)
        guard capacity <= maximumBytes + Int(kCCBlockSizeAES128) else { return nil }
        var output = [UInt8](repeating: 0, count: capacity)
        var moved = 0
        var options = padding ? CCOptions(kCCOptionPKCS7Padding) : CCOptions(0)
        if iv == nil { options |= CCOptions(kCCOptionECBMode) }
        let status: CCCryptorStatus = key.withUnsafeBytes { (keyPointer: UnsafeRawBufferPointer) -> CCCryptorStatus in
            let perform: (UnsafeRawPointer?) -> CCCryptorStatus = { ivPointer in
                input.withUnsafeBytes { (inputPointer: UnsafeRawBufferPointer) -> CCCryptorStatus in
                    output.withUnsafeMutableBytes { (outputPointer: UnsafeMutableRawBufferPointer) -> CCCryptorStatus in
                        CCCrypt(
                            CCOperation(operation == 1 ? kCCEncrypt : kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES128),
                            options,
                            keyPointer.baseAddress, key.count,
                            ivPointer,
                            inputPointer.baseAddress, input.count,
                            outputPointer.baseAddress, capacity,
                            &moved
                        )
                    }
                }
            }
            guard let iv else { return perform(nil) }
            return iv.withUnsafeBytes { perform($0.baseAddress) }
        }
        guard status == kCCSuccess else { return nil }
        return Array(output.prefix(moved))
    }

    private func digest(algorithm: String, input: [UInt8]) -> [UInt8]? {
        let data = Data(input)
        switch algorithm.uppercased() {
        case "MD5":
            return [UInt8](Insecure.MD5.hash(data: data))
        case "SHA-1", "SHA1":
            return [UInt8](Insecure.SHA1.hash(data: data))
        case "SHA-256", "SHA256":
            return [UInt8](SHA256.hash(data: data))
        case "SHA-384", "SHA384":
            return [UInt8](SHA384.hash(data: data))
        case "SHA-512", "SHA512":
            return [UInt8](SHA512.hash(data: data))
        default:
            return nil
        }
    }

    private func hmac(algorithm: String, key: [UInt8], input: [UInt8]) -> [UInt8]? {
        let symmetricKey = SymmetricKey(data: Data(key))
        let data = Data(input)
        switch algorithm.uppercased() {
        case "HMACSHA1":
            return [UInt8](HMAC<Insecure.SHA1>.authenticationCode(for: data, using: symmetricKey))
        case "HMACMD5":
            return [UInt8](HMAC<Insecure.MD5>.authenticationCode(for: data, using: symmetricKey))
        case "HMACSHA256":
            return [UInt8](HMAC<SHA256>.authenticationCode(for: data, using: symmetricKey))
        default:
            return nil
        }
    }

    private func randomBytes(_ count: Int) -> [UInt8]? {
        guard count >= 0, count <= maximumBytes else { return nil }
        guard count > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int32 in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else { return nil }
        return bytes
    }

    // MARK: - Gzip

    private func gzipCompress(_ input: [UInt8]) -> [UInt8]? {
        guard input.count <= maximumBytes else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(input.count / 2 + 64)
        let succeeded = input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            var placeholder: UInt8 = 0
            return withUnsafeMutablePointer(to: &placeholder) { (placeholderPointer: UnsafeMutablePointer<UInt8>) -> Bool in
                let source: UnsafeMutablePointer<Bytef>
                if let base = raw.baseAddress {
                    source = UnsafeMutablePointer(mutating: base.assumingMemoryBound(to: Bytef.self))
                } else {
                    source = placeholderPointer
                }
                var stream = z_stream()
                let initStatus = deflateInit2_(
                    &stream,
                    Z_DEFAULT_COMPRESSION,
                    Z_DEFLATED,
                    15 + 16,
                    8,
                    Z_DEFAULT_STRATEGY,
                    zlibVersion(),
                    Int32(MemoryLayout<z_stream>.size)
                )
                guard initStatus == Z_OK else { return false }
                defer { deflateEnd(&stream) }
                stream.next_in = source
                stream.avail_in = uInt(input.count)
                var buffer = [UInt8](repeating: 0, count: 32 * 1_024)
                var status: Int32 = Z_OK
                var failed = false
                repeat {
                    buffer.withUnsafeMutableBytes { (outRaw: UnsafeMutableRawBufferPointer) in
                        stream.next_out = outRaw.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(outRaw.count)
                        status = deflate(&stream, Z_FINISH)
                        let produced = outRaw.count - Int(stream.avail_out)
                        if produced > 0 {
                            output.append(contentsOf: outRaw.prefix(produced))
                        }
                    }
                    if status != Z_OK, status != Z_STREAM_END {
                        failed = true
                        break
                    }
                    if output.count > self.maximumBytes {
                        failed = true
                        break
                    }
                } while status != Z_STREAM_END
                return !failed
            }
        }
        guard succeeded else { return nil }
        return output
    }

    private func gzipDecompress(_ input: [UInt8]) -> [UInt8]? {
        guard !input.isEmpty, input.count <= maximumBytes else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(min(maximumBytes, input.count * 4))
        let succeeded = input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return false }
            var stream = z_stream()
            let initStatus = inflateInit2_(
                &stream,
                15 + 32,
                zlibVersion(),
                Int32(MemoryLayout<z_stream>.size)
            )
            guard initStatus == Z_OK else { return false }
            defer { inflateEnd(&stream) }
            stream.next_in = UnsafeMutablePointer(mutating: base.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(input.count)
            var buffer = [UInt8](repeating: 0, count: 32 * 1_024)
            var status: Int32 = Z_OK
            var failed = false
            repeat {
                buffer.withUnsafeMutableBytes { (outRaw: UnsafeMutableRawBufferPointer) in
                    stream.next_out = outRaw.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(outRaw.count)
                    status = inflate(&stream, Z_NO_FLUSH)
                    let produced = outRaw.count - Int(stream.avail_out)
                    if produced > 0 {
                        output.append(contentsOf: outRaw.prefix(produced))
                    }
                }
                if output.count > self.maximumBytes {
                    failed = true
                    break
                }
                if status == Z_STREAM_END { break }
                if status != Z_OK {
                    failed = true
                    break
                }
            } while true
            return !failed && status == Z_STREAM_END
        }
        guard succeeded else { return nil }
        return output
    }

    // MARK: - HTTP

    private func perform(method: String, url: String, body: Any?, headers: Any?, timeout: Any?) -> [String: Any] {
        let bodyBytes = byteArray(body)
        let bodyData = bodyBytes.map { Data($0) }
        let requestHeaders = headerMap(headers)
        var seconds = 30.0
        if let number = timeout as? NSNumber, number.doubleValue > 0 {
            seconds = number.doubleValue
        } else if let value = timeout as? Double, value > 0 {
            seconds = value
        }
        do {
            let response = try request(method, url, bodyData, requestHeaders, seconds)
            guard response.data.count <= maximumBytes else {
                return ["error": "Java HTTP response exceeds byte limit"]
            }
            return [
                "status": response.statusCode,
                "headers": response.headers,
                "data": Self.signed(data: response.data)
            ]
        } catch {
            return ["error": error.localizedDescription]
        }
    }

    private func formURLEncode(_ value: String, charset: String) -> String? {
        let bytes: [UInt8]
        switch charset.uppercased() {
        case "", "UTF-8", "UTF8":
            bytes = Array(value.utf8)
        case "ISO-8859-1", "US-ASCII":
            bytes = value.unicodeScalars.map { $0.value <= 0xFF ? UInt8($0.value) : 0x3F }
        default:
            return nil
        }
        var result = ""
        result.reserveCapacity(bytes.count * 3)
        for byte in bytes {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x2A:
                result.append(Character(Unicode.Scalar(byte)))
            case 0x20:
                result.append("+")
            default:
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }
}


// MARK: - JavaScript bootstrap

private extension JavaRuntimeBridge {
    static let bootstrapScript = #"""
    (function (global) {
      'use strict';

      var NativeString = global.String;
      var NativeArray = global.Array;
      var NativeObject = global.Object;
      var NativeError = global.Error;
      var MAX_BYTES = 2097152;
      if (typeof __legadoMaximumBytes === 'number' && __legadoMaximumBytes > 0) {
        MAX_BYTES = __legadoMaximumBytes;
      }

      function fail(name, message) {
        var error = new NativeError(message ? name + ': ' + message : name);
        error.name = name;
        throw error;
      }

      function isByteArray(value) {
        return value !== null && typeof value !== 'undefined' && typeof value !== 'string' &&
          (value instanceof NativeArray || (typeof value !== 'function' && typeof value.length === 'number'));
      }

      function unsignedBytes(value, label) {
        if (!isByteArray(value)) {
          fail('IllegalArgumentException', (label || 'value') + ' is not a byte array');
        }
        var result = [];
        for (var i = 0; i < value.length; i += 1) {
          var number = Number(value[i]);
          if (!isFinite(number)) {
            fail('IllegalArgumentException', (label || 'value') + ' contains a non-numeric item');
          }
          result.push(((number | 0) & 255));
        }
        return result;
      }

      function signedBytes(value, label) {
        var raw = unsignedBytes(value, label || 'bytes');
        for (var i = 0; i < raw.length; i += 1) {
          if (raw[i] > 127) {
            raw[i] -= 256;
          }
        }
        return raw;
      }

      function unbox(value) {
        if (value === null || typeof value === 'undefined') {
          fail('NullPointerException', 'value is null');
        }
        if (typeof value === 'string') {
          return value;
        }
        if (value instanceof JavaString) {
          return value._text;
        }
        if (typeof value.toString === 'function' && value.toString !== NativeObject.prototype.toString) {
          return value.toString();
        }
        return NativeString(value);
      }

      function checkCharset(name) {
        if (name !== 'UTF-8' && name !== 'ISO-8859-1' && name !== 'US-ASCII') {
          fail('UnsupportedCharsetException', name);
        }
        return name;
      }

      function charsetOf(charset) {
        if (charset === null || typeof charset === 'undefined') {
          return 'UTF-8';
        }
        if (typeof charset === 'string') {
          return checkCharset(charset.toUpperCase());
        }
        if (charset instanceof Charset) {
          return charset._name;
        }
        if (typeof charset.name === 'function') {
          return checkCharset(NativeString(charset.name()).toUpperCase());
        }
        return 'UTF-8';
      }

      function decodeBytes(bytes, charset) {
        var name = charsetOf(charset);
        var raw = unsignedBytes(bytes, 'bytes');
        var text = null;
        if (name === 'UTF-8') {
          text = __legadoStringFromUTF8(raw);
          if (text === null || typeof text === 'undefined') {
            text = __legadoStringFromLatin1(raw);
          }
        } else {
          text = __legadoStringFromLatin1(raw);
        }
        if (text === null || typeof text === 'undefined') {
          fail('IllegalArgumentException', 'cannot decode bytes');
        }
        return text;
      }

      function encodeBytes(text, charset) {
        var name = charsetOf(charset);
        var source = unbox(text);
        var bytes = name === 'UTF-8' ? __legadoUTF8Bytes(source) : __legadoBytesFromLatin1(source);
        if (bytes === null || typeof bytes === 'undefined') {
          fail('IllegalArgumentException', 'cannot encode string');
        }
        return signedBytes(bytes, 'bytes');
      }

      function Charset(name) {
        if (!(this instanceof Charset)) {
          return new Charset(name);
        }
        this._name = checkCharset(NativeString(name).toUpperCase());
      }
      Charset.prototype.name = function () { return this._name; };
      Charset.prototype.toString = function () { return this._name; };
      Charset.forName = function (name) { return new Charset(name); };
      Charset.isSupported = function (name) {
        try {
          checkCharset(NativeString(name).toUpperCase());
          return true;
        } catch (error) {
          return false;
        }
      };

      function JavaString(value, charset) {
        if (!(this instanceof JavaString)) {
          return new JavaString(value, charset);
        }
        if (value === null || typeof value === 'undefined') {
          fail('NullPointerException', 'String');
        }
        if (isByteArray(value)) {
          this._text = decodeBytes(value, charset);
        } else {
          this._text = unbox(value);
        }
      }
      JavaString.prototype.toString = function () { return this._text; };
      JavaString.prototype.valueOf = function () { return this._text; };
      JavaString.prototype.getBytes = function (charset) { return encodeBytes(this._text, charset); };
      JavaString.prototype.length = function () { return this._text.length; };
      JavaString.prototype.charAt = function (index) { return this._text.charAt(Number(index) | 0); };
      JavaString.prototype.substring = function (begin, end) {
        return new JavaString(this._text.substring(Number(begin) | 0, typeof end === 'undefined' ? undefined : Number(end) | 0));
      };
      JavaString.prototype.equals = function (other) { return this._text === unbox(other); };
      JavaString.valueOf = function (value) { return unbox(value); };

      NativeObject.defineProperty(global, '__legadoUnboxString', {
        value: function (value) {
          return value instanceof JavaString ? value._text
            : value instanceof NativeString ? NativeString(value) : value;
        }
      });

      function JavaException(message) {
        if (!(this instanceof JavaException)) {
          return new JavaException(message);
        }
        this._message = message === null || typeof message === 'undefined' ? '' : NativeString(message);
      }
      JavaException.prototype.getMessage = function () { return this._message; };
      JavaException.prototype.toString = function () { return 'java.lang.Exception: ' + this._message; };

      function IOException(message) {
        if (!(this instanceof IOException)) {
          return new IOException(message);
        }
        this._message = message === null || typeof message === 'undefined' ? '' : NativeString(message);
      }
      IOException.prototype.getMessage = function () { return this._message; };
      IOException.prototype.toString = function () { return 'java.io.IOException: ' + this._message; };

      function appendTo(target, bytes, offset, length) {
        if (typeof bytes === 'number') {
          target.push(bytes & 255);
          return;
        }
        var raw = unsignedBytes(bytes, 'bytes');
        var start = offset === null || typeof offset === 'undefined' ? 0 : Number(offset) | 0;
        var count = length === null || typeof length === 'undefined' ? raw.length - start : Number(length) | 0;
        if (start < 0 || count < 0 || start + count > raw.length) {
          fail('IndexOutOfBoundsException', 'write range');
        }
        for (var i = 0; i < count; i += 1) {
          target.push(raw[start + i]);
        }
      }

      function readFully(source) {
        var result = [];
        var buffer = new NativeArray(8192);
        var count = 0;
        while ((count = source.read(buffer, 0, buffer.length)) > 0) {
          for (var i = 0; i < count; i += 1) {
            result.push(buffer[i] & 255);
          }
        }
        return result;
      }

      function JavaInputStream(bytes) {
        if (!(this instanceof JavaInputStream)) {
          return new JavaInputStream(bytes);
        }
        this._bytes = signedBytes(bytes, 'bytes');
        this._position = 0;
      }
      JavaInputStream.prototype.read = function (target, offset, length) {
        if (typeof target === 'undefined') {
          if (this._position >= this._bytes.length) {
            return -1;
          }
          var single = this._bytes[this._position];
          this._position += 1;
          return single;
        }
        var start = offset === null || typeof offset === 'undefined' ? 0 : Number(offset) | 0;
        var count = length === null || typeof length === 'undefined' ? target.length - start : Number(length) | 0;
        if (count === 0) {
          return 0;
        }
        if (this._position >= this._bytes.length) {
          return -1;
        }
        var available = this._bytes.length - this._position;
        var produced = available < count ? available : count;
        for (var i = 0; i < produced; i += 1) {
          target[start + i] = this._bytes[this._position + i];
        }
        this._position += produced;
        return produced;
      };
      JavaInputStream.prototype.close = function () {};
      JavaInputStream.prototype.available = function () { return this._bytes.length - this._position; };

      function ByteArrayInputStream(bytes) {
        if (!(this instanceof ByteArrayInputStream)) {
          return new ByteArrayInputStream(bytes);
        }
        JavaInputStream.call(this, bytes);
      }
      ByteArrayInputStream.prototype = NativeObject.create(JavaInputStream.prototype);
      ByteArrayInputStream.prototype.constructor = ByteArrayInputStream;

      function GZIPInputStream(source) {
        if (!(this instanceof GZIPInputStream)) {
          return new GZIPInputStream(source);
        }
        if (!source || typeof source.read !== 'function') {
          fail('IOException', 'GZIPInputStream requires an input stream');
        }
        var plain = __legadoGzipDecompress(readFully(source));
        if (plain === null || typeof plain === 'undefined') {
          fail('IOException', 'invalid gzip stream');
        }
        JavaInputStream.call(this, plain);
      }
      GZIPInputStream.prototype = NativeObject.create(JavaInputStream.prototype);
      GZIPInputStream.prototype.constructor = GZIPInputStream;

      function GZIPOutputStream(target) {
        if (!(this instanceof GZIPOutputStream)) {
          return new GZIPOutputStream(target);
        }
        this._target = target;
        this._data = [];
        this._finished = false;
      }
      GZIPOutputStream.prototype.write = function (bytes, offset, length) {
        appendTo(this._data, bytes, offset, length);
      };
      GZIPOutputStream.prototype.finish = function () {
        if (this._finished) {
          return;
        }
        this._finished = true;
        var compressed = __legadoGzipCompress(this._data);
        if (compressed === null || typeof compressed === 'undefined') {
          fail('IOException', 'gzip compression failed');
        }
        this._target.write(compressed, 0, compressed.length);
        if (typeof this._target.flush === 'function') {
          this._target.flush();
        }
      };
      GZIPOutputStream.prototype.close = function () {
        this.finish();
        if (typeof this._target.close === 'function') {
          this._target.close();
        }
      };

      function ByteArrayOutputStream() {
        this._data = [];
      }
      ByteArrayOutputStream.prototype.write = function (bytes, offset, length) {
        if (bytes === null || typeof bytes === 'undefined') {
          fail('NullPointerException', 'bytes');
        }
        appendTo(this._data, bytes, offset, length);
      };
      ByteArrayOutputStream.prototype.toByteArray = function () {
        return signedBytes(this._data, 'bytes');
      };
      ByteArrayOutputStream.prototype.size = function () { return this._data.length; };
      ByteArrayOutputStream.prototype.toString = function () { return decodeBytes(this._data, 'UTF-8'); };

      function InputStreamReader(source, charset) {
        if (!(this instanceof InputStreamReader)) {
          return new InputStreamReader(source, charset);
        }
        if (!source || typeof source.read !== 'function') {
          fail('NullPointerException', 'InputStreamReader stream');
        }
        this._source = source;
        this._charset = charsetOf(charset);
        this._text = null;
        this._position = 0;
      }
      InputStreamReader.prototype._ensureText = function () {
        if (this._text === null) {
          this._text = decodeBytes(readFully(this._source), this._charset);
          this._position = 0;
        }
        return this._text;
      };
      InputStreamReader.prototype.read = function () {
        var text = this._ensureText();
        if (this._position >= text.length) {
          return -1;
        }
        var code = text.charCodeAt(this._position);
        this._position += 1;
        return code;
      };
      InputStreamReader.prototype.readLine = function () {
        var text = this._ensureText();
        if (this._position >= text.length) {
          return null;
        }
        var start = this._position;
        var index = start;
        while (index < text.length) {
          var code = text.charCodeAt(index);
          if (code === 10) {
            this._position = index + 1;
            return text.substring(start, index);
          }
          if (code === 13) {
            this._position = index + 1 < text.length && text.charCodeAt(index + 1) === 10 ? index + 2 : index + 1;
            return text.substring(start, index);
          }
          index += 1;
        }
        this._position = text.length;
        return text.substring(start);
      };
      InputStreamReader.prototype.close = function () {
        if (this._source && typeof this._source.close === 'function') {
          this._source.close();
        }
      };

      function BufferedReader(reader) {
        if (!(this instanceof BufferedReader)) {
          return new BufferedReader(reader);
        }
        if (!reader || typeof reader.readLine !== 'function') {
          fail('NullPointerException', 'BufferedReader reader');
        }
        this._reader = reader;
      }
      BufferedReader.prototype.readLine = function () { return this._reader.readLine(); };
      BufferedReader.prototype.close = function () {
        if (typeof this._reader.close === 'function') {
          this._reader.close();
        }
      };

      function JavaArrays() {}
      JavaArrays.copyOfRange = function (value, from, to) {
        if (!isByteArray(value)) {
          fail('NullPointerException', 'array');
        }
        var raw = unsignedBytes(value, 'array');
        var start = Number(from) | 0;
        var end = Number(to) | 0;
        if (start < 0 || start > raw.length || start > end) {
          fail('IllegalArgumentException', 'copyOfRange range');
        }
        if (end - start > MAX_BYTES) {
          fail('IllegalArgumentException', 'copyOfRange length exceeds limit');
        }
        var result = [];
        for (var i = start; i < end; i += 1) {
          result.push(i < raw.length ? raw[i] : 0);
        }
        return signedBytes(result, 'bytes');
      };

      function javaBase64Encode(bytes) {
        var encoded = __legadoBase64Encode(unsignedBytes(bytes, 'bytes'));
        if (encoded === null || typeof encoded === 'undefined') {
          fail('IllegalArgumentException', 'cannot encode base64');
        }
        return NativeString(encoded);
      }

      function javaBase64Decode(text) {
        var decoded = __legadoBase64Decode(unbox(text));
        if (decoded === null || typeof decoded === 'undefined') {
          fail('IllegalArgumentException', 'invalid base64 input');
        }
        return signedBytes(decoded, 'bytes');
      }

      function base64View() {
        return {
          encode: function (bytes) { return javaBase64Encode(bytes); },
          encodeToString: function (bytes) { return javaBase64Encode(bytes); },
          decode: function (text) { return javaBase64Decode(text); },
          getEncoder: function () { return base64View(); },
          getDecoder: function () { return base64View(); },
          getUrlEncoder: function () { return base64View(); },
          getUrlDecoder: function () { return base64View(); }
        };
      }

      function JavaBase64() {}
      JavaBase64.DEFAULT = 0;
      JavaBase64.NO_PADDING = 1;
      JavaBase64.NO_WRAP = 2;
      JavaBase64.NO_CLOSE = 4;
      JavaBase64.URL_SAFE = 8;
      JavaBase64.encode = function (bytes, flags) { return javaBase64Encode(bytes); };
      JavaBase64.encodeToString = function (bytes, flags) { return javaBase64Encode(bytes); };
      JavaBase64.decode = function (text, flags) { return javaBase64Decode(text); };
      JavaBase64.getEncoder = function () { return base64View(); };
      JavaBase64.getDecoder = function () { return base64View(); };
      JavaBase64.getUrlEncoder = function () { return base64View(); };
      JavaBase64.getUrlDecoder = function () { return base64View(); };

      function JavaURLEncoder() {}
      JavaURLEncoder.encode = function (value, charset) {
        var encoded = __legadoFormURLEncode(unbox(value), charsetOf(charset));
        if (encoded === null || typeof encoded === 'undefined') {
          fail('UnsupportedEncodingException', charsetOf(charset));
        }
        return NativeString(encoded);
      };

      function DatatypeConverter() {}
      DatatypeConverter.printBase64Binary = function (bytes) { return javaBase64Encode(bytes); };
      DatatypeConverter.parseBase64Binary = function (text) { return javaBase64Decode(text); };
      DatatypeConverter.printHexBinary = function (bytes) {
        var encoded = __legadoHexEncode(unsignedBytes(bytes, 'bytes'));
        if (encoded === null || typeof encoded === 'undefined') {
          fail('IllegalArgumentException', 'cannot encode hex');
        }
        return NativeString(encoded);
      };
      DatatypeConverter.parseHexBinary = function (text) {
        var source = unbox(text);
        if (source.length % 2 !== 0) {
          fail('IllegalArgumentException', 'odd hex length');
        }
        var result = [];
        for (var i = 0; i < source.length; i += 2) {
          var value = parseInt(source.substring(i, i + 2), 16);
          if (!isFinite(value)) {
            fail('IllegalArgumentException', 'invalid hex input');
          }
          result.push(value);
        }
        return signedBytes(result, 'bytes');
      };

      function SecureRandom() {
        this.__secureRandom = true;
      }
      SecureRandom.prototype.generateSeed = function (count) {
        var bytes = __legadoRandomBytes(Number(count) | 0);
        if (bytes === null || typeof bytes === 'undefined') {
          fail('InternalError', 'secure random failed');
        }
        return signedBytes(bytes, 'bytes');
      };
      SecureRandom.prototype.nextBytes = function (target) {
        if (!isByteArray(target)) {
          fail('NullPointerException', 'bytes');
        }
        var bytes = this.generateSeed(target.length);
        for (var i = 0; i < target.length; i += 1) {
          target[i] = bytes[i];
        }
      };

      function MessageDigest(name) {
        this._name = name;
        this._chunks = [];
      }
      MessageDigest.getInstance = function (name) {
        var normalized = NativeString(name).toUpperCase();
        if (normalized === 'SHA1') {
          normalized = 'SHA-1';
        } else if (normalized === 'SHA256') {
          normalized = 'SHA-256';
        } else if (normalized === 'SHA384') {
          normalized = 'SHA-384';
        } else if (normalized === 'SHA512') {
          normalized = 'SHA-512';
        }
        if (normalized !== 'MD5' && normalized !== 'SHA-1' && normalized !== 'SHA-256' &&
            normalized !== 'SHA-384' && normalized !== 'SHA-512') {
          fail('NoSuchAlgorithmException', name);
        }
        return new MessageDigest(normalized);
      };
      MessageDigest.prototype.update = function (bytes) {
        this._chunks.push(unsignedBytes(bytes, 'bytes'));
      };
      MessageDigest.prototype.digest = function (bytes) {
        if (typeof bytes !== 'undefined') {
          this.update(bytes);
        }
        var combined = [];
        for (var i = 0; i < this._chunks.length; i += 1) {
          var chunk = this._chunks[i];
          for (var j = 0; j < chunk.length; j += 1) {
            combined.push(chunk[j]);
          }
        }
        this._chunks = [];
        var result = __legadoDigest(this._name, combined);
        if (result === null || typeof result === 'undefined') {
          fail('NoSuchAlgorithmException', this._name);
        }
        return signedBytes(result, 'bytes');
      };
      MessageDigest.prototype.reset = function () { this._chunks = []; };

      function SecretKeySpec(key, algorithm) {
        if (!(this instanceof SecretKeySpec)) {
          return new SecretKeySpec(key, algorithm);
        }
        this._key = signedBytes(key, 'key');
        this._algorithm = algorithm === null || typeof algorithm === 'undefined' ? '' : NativeString(algorithm);
      }
      SecretKeySpec.prototype.getEncoded = function () {
        var copy = [];
        for (var i = 0; i < this._key.length; i += 1) {
          copy.push(this._key[i]);
        }
        return copy;
      };
      SecretKeySpec.prototype.getAlgorithm = function () { return this._algorithm; };

      function IvParameterSpec(iv) {
        if (!(this instanceof IvParameterSpec)) {
          return new IvParameterSpec(iv);
        }
        this._iv = signedBytes(iv, 'iv');
      }
      IvParameterSpec.prototype.getIV = function () {
        var copy = [];
        for (var i = 0; i < this._iv.length; i += 1) {
          copy.push(this._iv[i]);
        }
        return copy;
      };

      function normalizeTransformation(transformation) {
        var text = NativeString(transformation).toUpperCase();
        if (text === 'AES/CBC/PKCS5PADDING' || text === 'AES/CBC/PKCS7PADDING') {
          return { name: text, padding: 1, cbc: true };
        }
        if (text === 'AES/CBC/NOPADDING') {
          return { name: text, padding: 0, cbc: true };
        }
        if (text === 'AES' || text === 'AES/ECB/PKCS5PADDING' || text === 'AES/ECB/PKCS7PADDING') {
          return { name: text, padding: 1, cbc: false };
        }
        if (text === 'AES/ECB/NOPADDING') {
          return { name: text, padding: 0, cbc: false };
        }
        fail('NoSuchAlgorithmException', transformation);
      }

      function Cipher(specification) {
        this._specification = specification;
        this._operation = null;
        this._key = null;
        this._iv = null;
      }
      Cipher.ENCRYPT_MODE = 1;
      Cipher.DECRYPT_MODE = 2;
      Cipher.getInstance = function (transformation) {
        return new Cipher(normalizeTransformation(transformation));
      };
      Cipher.prototype.init = function (operation, key, iv) {
        if (Number(operation) !== 1 && Number(operation) !== 2) {
          fail('InvalidKeyException', 'unsupported cipher mode');
        }
        if (!(key instanceof SecretKeySpec)) {
          fail('InvalidKeyException', 'SecretKeySpec required');
        }
        if (this._specification.cbc && !(iv instanceof IvParameterSpec)) {
          fail('InvalidAlgorithmParameterException', 'IvParameterSpec required for CBC');
        }
        var keyBytes = key.getEncoded();
        if (keyBytes.length !== 16 && keyBytes.length !== 24 && keyBytes.length !== 32) {
          fail('InvalidKeyException', 'unsupported AES key length');
        }
        var ivBytes = null;
        if (this._specification.cbc) {
          ivBytes = iv.getIV();
          if (ivBytes.length !== 16) {
            fail('InvalidAlgorithmParameterException', 'AES CBC requires a 16 byte IV');
          }
        }
        this._operation = Number(operation);
        this._key = keyBytes;
        this._iv = ivBytes;
      };
      Cipher.prototype.doFinal = function (input) {
        if (this._operation === null) {
          fail('IllegalStateException', 'Cipher not initialized');
        }
        var data = unsignedBytes(input, 'input');
        var output = __legadoAESCBC(this._operation, this._key, this._iv, data, this._specification.padding);
        if (output === null || typeof output === 'undefined') {
          fail('IllegalBlockSizeException', 'cipher operation failed');
        }
        return signedBytes(output, 'bytes');
      };

      function createSymmetricCrypto(name, key, iv) {
        var method = NativeString(name).toUpperCase();
        var cbc = method === 'AES/CBC/PKCS5PADDING' || method === 'AES/CBC/PKCS7PADDING';
        if (!cbc && !['AES', 'AES/ECB/PKCS5PADDING', 'AES/ECB/PKCS7PADDING'].includes(method)) {
          fail('NoSuchAlgorithmException', name);
        }
        function bytes(value) {
          return typeof value === 'string' ? __legadoUTF8Bytes(value) : unsignedBytes(value, 'input');
        }
        var secret = bytes(key), vector = cbc ? bytes(iv) : null;
        function transform(mode, input) {
          var result = __legadoAES(mode, secret, vector, input, 1);
          if (!Array.isArray(result)) {
            fail('InvalidKeyException', 'invalid AES key, IV or input');
          }
          return result;
        }
        function encrypt(value) { return transform(1, bytes(value)); }
        function decrypt(value) {
          var input = typeof value === 'string' ? __legadoBase64Decode(value) : bytes(value);
          return transform(2, input);
        }
        var crypto = {
          encrypt: encrypt,
          decrypt: decrypt,
          encryptBase64: function (value) { return __legadoBase64Encode(encrypt(value)); },
          decryptStr: function (value) { return __legadoStringFromUTF8(decrypt(value)); }
        };
        return crypto;
      }

      function Mac(algorithm) {
        this._algorithm = algorithm;
        this._key = null;
      }
      Mac.getInstance = function (algorithm) {
        var text = NativeString(algorithm).toUpperCase();
        if (text !== 'HMACSHA1' && text !== 'HMACMD5' && text !== 'HMACSHA256') {
          fail('NoSuchAlgorithmException', algorithm);
        }
        return new Mac(text);
      };
      Mac.prototype.init = function (key) {
        if (!(key instanceof SecretKeySpec)) {
          fail('InvalidKeyException', 'SecretKeySpec required');
        }
        this._key = key.getEncoded();
      };
      Mac.prototype.doFinal = function (input) {
        if (this._key === null) {
          fail('IllegalStateException', 'Mac not initialized');
        }
        var data = typeof input === 'undefined' || input === null ? [] : unsignedBytes(input, 'input');
        var result = __legadoHmac(this._algorithm, this._key, data);
        if (result === null || typeof result === 'undefined') {
          fail('NoSuchAlgorithmException', this._algorithm);
        }
        return signedBytes(result, 'bytes');
      };

      var BigIntValue = global.BigInt;
      var BIG_ZERO = BigIntValue(0);
      var BIG_ONE = BigIntValue(1);
      var BIG_EIGHT = BigIntValue(8);

      function bigFromMagnitudeBytes(bytes) {
        var value = BIG_ZERO;
        for (var i = 0; i < bytes.length; i += 1) {
          value = (value << BIG_EIGHT) | BigIntValue(bytes[i]);
        }
        return value;
      }

      function bigBitLength(magnitude) {
        var digits = magnitude.toString(16);
        var lead = parseInt(digits.charAt(0), 16);
        var bits = 0;
        while (lead > 0) {
          bits += 1;
          lead >>= 1;
        }
        return (digits.length - 1) * 4 + bits;
      }

      function bigFromValue(value) {
        var result = new BigInteger('0', 16);
        result._value = value;
        return result;
      }

      function BigInteger(value, second, third) {
        if (!(this instanceof BigInteger)) {
          return new BigInteger(value, second, third);
        }
        if (typeof value === 'number' && second && second.__secureRandom) {
          var bits = Math.max(1, Number(value) | 0);
          var byteCount = Math.ceil(bits / 8);
          var random = __legadoRandomBytes(byteCount);
          if (random === null || typeof random === 'undefined') {
            fail('InternalError', 'secure random failed');
          }
          var generated = bigFromMagnitudeBytes(unsignedBytes(random, 'bytes'));
          var excess = byteCount * 8 - bits;
          if (excess > 0) {
            generated = generated & ((BIG_ONE << BigIntValue(bits)) - BIG_ONE);
          }
          this._value = generated === BIG_ZERO ? BIG_ONE : generated;
          return;
        }
        if (typeof value === 'number' && isByteArray(second)) {
          var magnitude = bigFromMagnitudeBytes(unsignedBytes(second, 'magnitude'));
          this._value = Number(value) < 0 ? -magnitude : magnitude;
          return;
        }
        if (typeof value === 'number' && (second === null || typeof second === 'undefined')) {
          var integer = Number(value);
          if (!isFinite(integer) || integer !== Math.floor(integer)) {
            fail('NumberFormatException', NativeString(value));
          }
          this._value = BigIntValue(integer);
          return;
        }
        if (typeof value === 'string') {
          var radix = second === null || typeof second === 'undefined' ? 10 : Number(second) | 0;
          var source = NativeString(value).trim();
          var sign = 1;
          if (source.charAt(0) === '-') {
            sign = -1;
            source = source.substring(1);
          } else if (source.charAt(0) === '+') {
            source = source.substring(1);
          }
          if (radix === 16) {
            if (!/^[0-9a-fA-F]+$/.test(source)) {
              fail('NumberFormatException', NativeString(value));
            }
            this._value = BigIntValue('0x' + source) * BigIntValue(sign);
            return;
          }
          if (radix === 10) {
            if (!/^[0-9]+$/.test(source)) {
              fail('NumberFormatException', NativeString(value));
            }
            this._value = BigIntValue(source) * BigIntValue(sign);
            return;
          }
          fail('NumberFormatException', 'radix ' + radix + ' is not supported');
        }
        fail('NumberFormatException', 'unsupported BigInteger constructor arguments');
      }

      BigInteger.prototype._operand = function (other) {
        if (!(other instanceof BigInteger)) {
          fail('IllegalArgumentException', 'BigInteger expected');
        }
        return other._value;
      };
      BigInteger.prototype.add = function (other) {
        return bigFromValue(this._value + this._operand(other));
      };
      BigInteger.prototype.subtract = function (other) {
        return bigFromValue(this._value - this._operand(other));
      };
      BigInteger.prototype.multiply = function (other) {
        return bigFromValue(this._value * this._operand(other));
      };
      BigInteger.prototype.divide = function (other) {
        var divisor = this._operand(other);
        if (divisor === BIG_ZERO) {
          fail('ArithmeticException', 'division by zero');
        }
        return bigFromValue(this._value / divisor);
      };
      BigInteger.prototype.mod = function (other) {
        var modulus = this._operand(other);
        if (modulus <= BIG_ZERO) {
          fail('ArithmeticException', 'modulus must be positive');
        }
        var remainder = this._value % modulus;
        return bigFromValue(remainder < BIG_ZERO ? remainder + modulus : remainder);
      };
      BigInteger.prototype.modPow = function (exponent, modulus) {
        var power = this._operand(exponent);
        var divisor = this._operand(modulus);
        if (divisor <= BIG_ZERO) {
          fail('ArithmeticException', 'modulus must be positive');
        }
        if (power < BIG_ZERO) {
          fail('ArithmeticException', 'exponent must be non-negative');
        }
        var base = this._value % divisor;
        if (base < BIG_ZERO) {
          base += divisor;
        }
        var accumulator = BIG_ONE % divisor;
        var remaining = power;
        while (remaining > BIG_ZERO) {
          if ((remaining & BIG_ONE) === BIG_ONE) {
            accumulator = (accumulator * base) % divisor;
          }
          base = (base * base) % divisor;
          remaining = remaining >> BIG_ONE;
        }
        return bigFromValue(accumulator);
      };
      BigInteger.prototype.compareTo = function (other) {
        var value = this._operand(other);
        if (this._value === value) {
          return 0;
        }
        return this._value < value ? -1 : 1;
      };
      BigInteger.prototype.equals = function (other) {
        return other instanceof BigInteger && this._value === other._value;
      };
      BigInteger.prototype.signum = function () {
        return this._value === BIG_ZERO ? 0 : (this._value < BIG_ZERO ? -1 : 1);
      };
      BigInteger.prototype.bitLength = function () {
        if (this._value === BIG_ZERO) {
          return 0;
        }
        return bigBitLength(this._value < BIG_ZERO ? -this._value : this._value);
      };
      BigInteger.prototype.intValue = function () {
        return Number(BigIntValue.asIntN(32, this._value));
      };
      BigInteger.prototype.toByteArray = function () {
        if (this._value === BIG_ZERO) {
          return [0];
        }
        var text = '';
        var index = 0;
        if (this._value > BIG_ZERO) {
          text = this._value.toString(16);
          if (text.length % 2 === 1) {
            text = '0' + text;
          }
          if (parseInt(text.charAt(0), 16) >= 8) {
            text = '00' + text;
          }
          var positive = [];
          for (index = 0; index < text.length; index += 2) {
            positive.push(parseInt(text.substring(index, index + 2), 16));
          }
          return signedBytes(positive, 'bytes');
        }
        var magnitude = -this._value;
        var bitCount = bigBitLength(magnitude);
        var length = Math.max(1, Math.ceil(bitCount / 8));
        while (magnitude > (BIG_ONE << BigIntValue(length * 8 - 1))) {
          length += 1;
        }
        text = ((BIG_ONE << BigIntValue(length * 8)) + this._value).toString(16);
        while (text.length < length * 2) {
          text = '0' + text;
        }
        var negativeBytes = [];
        for (index = 0; index < length; index += 1) {
          negativeBytes.push(parseInt(text.substring(index * 2, index * 2 + 2), 16));
        }
        return signedBytes(negativeBytes, 'bytes');
      };
      BigInteger.prototype.toString = function (radix) {
        var base = radix === null || typeof radix === 'undefined' ? 10 : Number(radix) | 0;
        if (base < 2 || base > 36) {
          fail('UnsupportedOperationException', 'radix ' + base);
        }
        return this._value.toString(base);
      };
      BigInteger.valueOf = function (value) {
        var number = Number(value);
        if (!isFinite(number) || number !== Math.floor(number)) {
          fail('NumberFormatException', NativeString(value));
        }
        return bigFromValue(BigIntValue(number));
      };
      BigInteger.ONE = new BigInteger('1', 16);
      BigInteger.ZERO = new BigInteger('0', 16);
      BigInteger.TEN = new BigInteger('a', 16);

      function JavaUUID(text) {
        this._text = text;
      }
      JavaUUID.randomUUID = function () {
        var random = __legadoRandomBytes(16);
        if (random === null || typeof random === 'undefined') {
          fail('InternalError', 'secure random failed');
        }
        var bytes = unsignedBytes(random, 'bytes');
        bytes[6] = (bytes[6] & 15) | 64;
        bytes[8] = (bytes[8] & 63) | 128;
        var text = '';
        for (var i = 0; i < 16; i += 1) {
          if (i === 4 || i === 6 || i === 8 || i === 10) {
            text += '-';
          }
          text += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16);
        }
        return new JavaUUID(text);
      };
      JavaUUID.prototype.toString = function () { return this._text; };

      function JavaURL(specification) {
        this._specification = NativeString(specification);
      }
      JavaURL.prototype.toString = function () { return this._specification; };
      JavaURL.prototype.openConnection = function () {
        return new HttpURLConnection(this._specification);
      };

      function HttpURLConnection(specification) {
        this._specification = specification;
        this._method = 'GET';
        this._headers = {};
        this._connectTimeout = 0;
        this._readTimeout = 0;
        this._body = null;
        this._executed = false;
        this._status = 0;
        this._responseHeaders = {};
        this._data = [];
        this._error = null;
      }
      HttpURLConnection.prototype.setRequestMethod = function (method) {
        if (this._executed) {
          fail('IllegalStateException', 'connection already established');
        }
        this._method = NativeString(method).toUpperCase();
      };
      HttpURLConnection.prototype.setDoOutput = function (flag) {
        this._doOutput = !!flag;
      };
      HttpURLConnection.prototype.setDoInput = function (flag) {
        this._doInput = !!flag;
      };
      HttpURLConnection.prototype.setRequestProperty = function (name, value) {
        if (this._executed) {
          fail('IllegalStateException', 'connection already established');
        }
        this._headers[NativeString(name)] = NativeString(value);
      };
      HttpURLConnection.prototype.addRequestProperty = function (name, value) {
        var key = NativeString(name);
        var current = this._headers[key];
        this._headers[key] = current ? current + ', ' + NativeString(value) : NativeString(value);
      };
      HttpURLConnection.prototype.setConnectTimeout = function (milliseconds) {
        this._connectTimeout = Number(milliseconds) | 0;
      };
      HttpURLConnection.prototype.setReadTimeout = function (milliseconds) {
        this._readTimeout = Number(milliseconds) | 0;
      };
      HttpURLConnection.prototype.getOutputStream = function () {
        var connection = this;
        if (connection._executed) {
          fail('IllegalStateException', 'connection already established');
        }
        if (connection._body === null) {
          connection._body = [];
        }
        return {
          write: function (bytes, offset, length) {
            appendTo(connection._body, bytes, offset, length);
          },
          flush: function () {},
          close: function () {}
        };
      };
      HttpURLConnection.prototype._ensureExecuted = function () {
        if (this._executed) {
          return;
        }
        this._executed = true;
        var timeout = Math.max(this._connectTimeout, this._readTimeout);
        var seconds = timeout > 0 ? timeout / 1000 : 30;
        var body = this._body !== null && this._method !== 'GET' && this._method !== 'HEAD' ? this._body : null;
        var result = __legadoHTTPRequest(this._method, this._specification, body, this._headers, seconds);
        if (result === null || typeof result === 'undefined' || result.error !== null && typeof result.error !== 'undefined') {
          this._error = new Error(result && result.error ? result.error : 'request failed');
          return;
        }
        this._status = Number(result.status) | 0;
        this._responseHeaders = result.headers || {};
        this._data = signedBytes(result.data || [], 'bytes');
      };
      HttpURLConnection.prototype._failIfNeeded = function () {
        if (this._error !== null) {
          fail('IOException', this._error.message);
        }
      };
      HttpURLConnection.prototype.getResponseCode = function () {
        this._ensureExecuted();
        this._failIfNeeded();
        return this._status;
      };
      HttpURLConnection.prototype.getHeaderField = function (name) {
        this._ensureExecuted();
        this._failIfNeeded();
        var target = NativeString(name).toLowerCase();
        var headers = this._responseHeaders || {};
        for (var key in headers) {
          if (NativeObject.prototype.hasOwnProperty.call(headers, key) && NativeString(key).toLowerCase() === target) {
            return NativeString(headers[key]);
          }
        }
        return null;
      };
      HttpURLConnection.prototype.getInputStream = function () {
        this._ensureExecuted();
        this._failIfNeeded();
        if (this._status >= 400) {
          fail('IOException', 'HTTP ' + this._status);
        }
        return new JavaInputStream(this._data);
      };
      HttpURLConnection.prototype.getErrorStream = function () {
        this._ensureExecuted();
        this._failIfNeeded();
        if (this._status < 400) {
          return null;
        }
        return new JavaInputStream(this._data);
      };
      HttpURLConnection.prototype.disconnect = function () {};

      function namespace(path) {
        var section = {};
        NativeObject.defineProperty(section, '__javaPath', { value: path, enumerable: false });
        return section;
      }

      function javaClass(ctor, simpleName) {
        if (!NativeObject.prototype.hasOwnProperty.call(ctor, '__javaSimpleName')) {
          NativeObject.defineProperty(ctor, '__javaSimpleName', { value: simpleName, enumerable: false });
        }
        return NativeObject.freeze(ctor);
      }

      var javaLang = namespace('java.lang');
      javaLang.String = javaClass(JavaString, 'String');
      javaLang.Exception = javaClass(JavaException, 'Exception');
      javaLang.RuntimeException = javaClass(JavaException, 'RuntimeException');

      var javaMath = namespace('java.math');
      javaMath.BigInteger = javaClass(BigInteger, 'BigInteger');

      var javaNet = namespace('java.net');
      javaNet.URL = javaClass(JavaURL, 'URL');
      javaNet.URLEncoder = javaClass(JavaURLEncoder, 'URLEncoder');

      var javaUtil = namespace('java.util');
      javaUtil.Base64 = javaClass(JavaBase64, 'Base64');
      javaUtil.Arrays = javaClass(JavaArrays, 'Arrays');
      javaUtil.UUID = javaClass(JavaUUID, 'UUID');

      var javaUtilZip = namespace('java.util.zip');
      javaUtilZip.GZIPInputStream = javaClass(GZIPInputStream, 'GZIPInputStream');
      javaUtilZip.GZIPOutputStream = javaClass(GZIPOutputStream, 'GZIPOutputStream');

      var javaIo = namespace('java.io');
      javaIo.ByteArrayOutputStream = javaClass(ByteArrayOutputStream, 'ByteArrayOutputStream');
      javaIo.InputStream = javaClass(JavaInputStream, 'InputStream');
      javaIo.InputStreamReader = javaClass(InputStreamReader, 'InputStreamReader');
      javaIo.ByteArrayInputStream = javaClass(ByteArrayInputStream, 'ByteArrayInputStream');
      javaIo.BufferedReader = javaClass(BufferedReader, 'BufferedReader');
      javaIo.IOException = javaClass(IOException, 'IOException');

      var javaSecurity = namespace('java.security');
      javaSecurity.SecureRandom = javaClass(SecureRandom, 'SecureRandom');
      javaSecurity.MessageDigest = javaClass(MessageDigest, 'MessageDigest');

      var javaNioCharset = namespace('java.nio.charset');
      javaNioCharset.Charset = javaClass(Charset, 'Charset');

      var javaNio = namespace('java.nio');
      javaNio.charset = javaNioCharset;

      var javaxCryptoSepc = namespace('javax.crypto.spec');
      javaxCryptoSepc.SecretKeySpec = javaClass(SecretKeySpec, 'SecretKeySpec');
      javaxCryptoSepc.IvParameterSpec = javaClass(IvParameterSpec, 'IvParameterSpec');

      var javaxCrypto = namespace('javax.crypto');
      javaxCrypto.Cipher = javaClass(Cipher, 'Cipher');
      javaxCrypto.Mac = javaClass(Mac, 'Mac');
      javaxCrypto.spec = javaxCryptoSepc;

      var javaxXmlBind = namespace('javax.xml.bind');
      javaxXmlBind.DatatypeConverter = javaClass(DatatypeConverter, 'DatatypeConverter');

      var javaxXml = namespace('javax.xml');
      javaxXml.bind = javaxXmlBind;

      var javax = namespace('javax');
      javax.crypto = javaxCrypto;
      javax.xml = javaxXml;

      var androidUtil = namespace('android.util');
      androidUtil.Base64 = javaClass(JavaBase64, 'Base64');

      var android = namespace('android');
      android.util = androidUtil;

      var java = namespace('java');
      java.lang = javaLang;
      java.math = javaMath;
      java.net = javaNet;
      java.util = javaUtil;
      java.util.zip = javaUtilZip;
      java.io = javaIo;
      java.security = javaSecurity;
      java.nio = javaNio;
      java.createSymmetricCrypto = createSymmetricCrypto;

      NativeObject.freeze(javaLang);
      NativeObject.freeze(javaMath);
      NativeObject.freeze(javaNet);
      NativeObject.freeze(javaUtil);
      NativeObject.freeze(javaUtilZip);
      NativeObject.freeze(javaIo);
      NativeObject.freeze(javaSecurity);
      NativeObject.freeze(javaNioCharset);
      NativeObject.freeze(javaNio);
      NativeObject.freeze(javaxCryptoSepc);
      NativeObject.freeze(javaxCrypto);
      NativeObject.freeze(javaxXmlBind);
      NativeObject.freeze(javaxXml);
      NativeObject.freeze(javax);
      NativeObject.freeze(androidUtil);
      NativeObject.freeze(android);
      NativeObject.freeze(java);

      var packages = NativeObject.freeze({ java: java, javax: javax, android: android });

      var allowedPackages = {
        'java.lang': true,
        'java.math': true,
        'java.net': true,
        'java.util': true,
        'java.util.zip': true,
        'java.io': true,
        'java.security': true,
        'java.nio.charset': true,
        'javax.crypto': true,
        'javax.crypto.spec': true,
        'javax.xml.bind': true,
        'android.util': true
      };

      function JavaImporter() {
        NativeObject.defineProperty(this, '__importedNames', { value: [], enumerable: false });
        if (arguments.length > 0) {
          for (var index = 0; index < arguments.length; index += 1) {
            if (typeof arguments[index] === 'function') {
              this.importClass(arguments[index]);
            } else {
              this.importPackage(arguments[index]);
            }
          }
        }
      }
      JavaImporter.prototype.importPackage = function () {
        for (var index = 0; index < arguments.length; index += 1) {
          var section = arguments[index];
          if (!section || typeof section !== 'object' || typeof section.__javaPath !== 'string' || !allowedPackages[section.__javaPath]) {
            fail('UnsupportedOperationException', 'package is not available');
          }
          for (var key in section) {
            if (NativeObject.prototype.hasOwnProperty.call(section, key) && typeof section[key] === 'function') {
              this._import(key, section[key]);
            }
          }
        }
      };
      JavaImporter.prototype.importClass = function (ctor) {
        if (typeof ctor !== 'function') {
          fail('IllegalArgumentException', 'class expected');
        }
        var simpleName = ctor.__javaSimpleName || ctor.name;
        if (!simpleName) {
          fail('IllegalArgumentException', 'class is missing a name');
        }
        this._import(simpleName, ctor);
      };
      JavaImporter.prototype._import = function (name, value) {
        if (this.__importedNames.indexOf(name) !== -1) {
          return;
        }
        this.__importedNames.push(name);
        NativeObject.defineProperty(this, name, { value: value, enumerable: true, configurable: true, writable: false });
      };

      NativeObject.defineProperty(global, 'Packages', { value: packages, enumerable: true, configurable: true, writable: true });
      NativeObject.defineProperty(global, 'JavaImporter', { value: NativeObject.freeze(JavaImporter), enumerable: true, configurable: true, writable: true });
    })(typeof globalThis !== 'undefined' ? globalThis : this);
    """#
}
