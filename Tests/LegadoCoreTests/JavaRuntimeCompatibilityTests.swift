import Foundation
import JavaScriptCore
import Testing
@testable import LegadoCore

@Suite("Java runtime compatibility")
struct JavaRuntimeCompatibilityTests {
    private struct EvaluationFailure: Error, CustomStringConvertible {
        let script: String
        let message: String

        var description: String { "Java runtime evaluation failed: \(message)\n\(script)" }
    }

    private final class RequestRecorder: @unchecked Sendable {
        struct Record: Sendable {
            let method: String
            let url: String
            let body: Data?
            let headers: [String: String]
            let timeout: Double
        }

        private let lock = NSLock()
        private var records: [Record] = []

        func append(method: String, url: String, body: Data?, headers: [String: String], timeout: Double) {
            lock.lock()
            defer { lock.unlock() }
            records.append(Record(method: method, url: url, body: body, headers: headers, timeout: timeout))
        }

        var all: [Record] {
            lock.lock()
            defer { lock.unlock() }
            return records
        }
    }

    private static func signedList(_ bytes: [UInt8]) -> String {
        let values = bytes.map { value -> String in
            String(value > 127 ? Int(value) - 256 : Int(value))
        }
        return "[" + values.joined(separator: ",") + "]"
    }

    private static func makeContext(
        maximumBytes: Int = 64 * 1_024,
        request: @escaping (String, String, Data?, [String: String], Double) throws -> HTTPResponse = {
            method, url, _, _, _ in
            HTTPResponse(
                data: Data(),
                statusCode: 200,
                headers: [:],
                finalURL: URL(string: url) ?? URL(fileURLWithPath: "/")
            )
        }
    ) -> JSContext {
        let context = JSContext()!
        JavaRuntimeCompatibility.install(in: context, maximumBytes: maximumBytes, request: request)
        return context
    }

    @discardableResult
    private static func evaluate(_ script: String, in context: JSContext) throws -> String {
        guard let value = context.evaluateScript(script) else {
            throw EvaluationFailure(script: script, message: context.exception?.toString() ?? "no result")
        }
        if let exception = context.exception {
            context.exception = nil
            throw EvaluationFailure(script: script, message: exception.toString() ?? "unknown exception")
        }
        return value.toString() ?? ""
    }

    @Test func latin1AndUTF8StringsMatchJavaEncoding() throws {
        let context = Self.makeContext()
        let result = try Self.evaluate(
            """
            var Charset = Packages.java.nio.charset.Charset;
            var JString = Packages.java.lang.String;
            var all = [];
            for (var i = 0; i < 256; i += 1) { all.push(i); }
            var latin = new JString(all, Charset.forName('ISO-8859-1'));
            var round = new JString(latin).getBytes(Charset.forName('ISO-8859-1'));
            var utf = new JString([-28, -72, -83], Charset.forName('UTF-8'));
            round.join(',') + '|' + String(utf) + '|' + String(latin).length;
            """,
            in: context
        )
        let signed = (0...255)
            .map { $0 > 127 ? String($0 - 256) : String($0) }
            .joined(separator: ",")
        #expect(result == signed + "|中|256")
    }

    @Test func malformedUTF8IsReplacedLikeJava() throws {
        let context = Self.makeContext()
        let result = try Self.evaluate(
            """
            var decoded = new Packages.java.lang.String(
                [-28, -72],
                Packages.java.nio.charset.Charset.forName('UTF-8')
            );
            String(decoded).length + '|' + (String(decoded) === String.fromCharCode(65533));
            """,
            in: context
        )
        #expect(result == "1|true")
    }

    @Test func aesCBCNoPaddingMatchesNISTVector() throws {
        let context = Self.makeContext()
        let key: [UInt8] = [0x2B, 0x7E, 0x15, 0x16, 0x28, 0xAE, 0xD2, 0xA6, 0xAB, 0xF7, 0x15, 0x88, 0x09, 0xCF, 0x4F, 0x3C]
        let iv: [UInt8] = Array(UInt8(0)...UInt8(15))
        let plaintext: [UInt8] = [0x6B, 0xC1, 0xBE, 0xE2, 0x2E, 0x40, 0x9F, 0x96, 0xE9, 0x3D, 0x7E, 0x11, 0x73, 0x93, 0x17, 0x2A]
        let ciphertext: [UInt8] = [0x76, 0x49, 0xAB, 0xAC, 0x81, 0x19, 0xB2, 0x46, 0xCE, 0xE9, 0x8E, 0x9B, 0x12, 0xE9, 0x19, 0x7D]
        let result = try Self.evaluate(
            """
            var Cipher = Packages.javax.crypto.Cipher;
            var key = new Packages.javax.crypto.spec.SecretKeySpec(\(Self.signedList(key)), 'AES');
            var iv = new Packages.javax.crypto.spec.IvParameterSpec(\(Self.signedList(iv)));
            var cipher = Cipher.getInstance('AES/CBC/NoPadding');
            cipher.init(1, key, iv);
            var encrypted = cipher.doFinal(\(Self.signedList(plaintext)));
            cipher.init(2, key, iv);
            var decrypted = cipher.doFinal(encrypted);
            encrypted.join(',') + '|' + decrypted.join(',');
            """,
            in: context
        )
        #expect(result == ciphertext.map { String(Int8(bitPattern: $0)) }.joined(separator: ",")
            + "|" + plaintext.map { String(Int8(bitPattern: $0)) }.joined(separator: ","))
    }

    @Test func aesCBCPKCS5PaddingRoundTripsAndMatchesRFCVector() throws {
        let context = Self.makeContext()
        let key: [UInt8] = [6, 169, 33, 64, 54, 184, 161, 91, 81, 46, 3, 213, 52, 18, 0, 6]
        let iv: [UInt8] = [61, 175, 186, 66, 157, 158, 180, 48, 180, 34, 218, 128, 44, 159, 172, 65]
        let plaintext = Array("Single block msg".utf8)
        let ciphertext: [UInt8] = [227, 83, 119, 156, 16, 121, 174, 184, 39, 8, 148, 45, 190, 119, 24, 26]
        let result = try Self.evaluate(
            """
            var Cipher = Packages.javax.crypto.Cipher;
            var key = new Packages.javax.crypto.spec.SecretKeySpec(\(Self.signedList(key)), 'AES');
            var iv = new Packages.javax.crypto.spec.IvParameterSpec(\(Self.signedList(iv)));
            var noPadding = Cipher.getInstance('AES/CBC/NoPadding');
            noPadding.init(1, key, iv);
            var vector = noPadding.doFinal(\(Self.signedList(plaintext)));
            var cipher = Cipher.getInstance('AES/CBC/PKCS5Padding');
            cipher.init(1, key, iv);
            var encrypted = cipher.doFinal(\(Self.signedList(plaintext)));
            cipher.init(2, key, iv);
            var decrypted = String(new Packages.java.lang.String(cipher.doFinal(encrypted)));
            vector.join(',') + '|' + decrypted + '|' + encrypted.length;
            """,
            in: context
        )
        #expect(result == ciphertext.map { String(Int8(bitPattern: $0)) }.joined(separator: ",")
            + "|Single block msg|32")
    }

    @Test func aesCBCPKCS5PaddingRoundTripsEmptyPlaintext() throws {
        let result = try Self.evaluate(
            """
            var Cipher = Packages.javax.crypto.Cipher;
            var key = new Packages.javax.crypto.spec.SecretKeySpec(new Array(16).fill(0), 'AES');
            var iv = new Packages.javax.crypto.spec.IvParameterSpec(new Array(16).fill(0));
            var cipher = Cipher.getInstance('AES/CBC/PKCS5Padding');
            cipher.init(Cipher.ENCRYPT_MODE, key, iv);
            var encrypted = cipher.doFinal([]);
            cipher.init(Cipher.DECRYPT_MODE, key, iv);
            encrypted.length + '|' + cipher.doFinal(encrypted).length;
            """,
            in: Self.makeContext()
        )
        #expect(result == "16|0")
    }

    @Test func messageDigestsMatchKnownVectors() throws {
        let context = Self.makeContext()
        let result = try Self.evaluate(
            """
            var MessageDigest = Packages.java.security.MessageDigest;
            var Hex = Packages.javax.xml.bind.DatatypeConverter;
            var md5 = MessageDigest.getInstance('MD5');
            md5.update([97]); md5.update([98, 99]);
            var sha512 = MessageDigest.getInstance('SHA-512');
            sha512.update([97, 98, 99]);
            Hex.printHexBinary(md5.digest()) + '|' + Hex.printHexBinary(sha512.digest());
            """,
            in: context
        )
        let expectedMD5 = "900150983CD24FB0D6963F7D28E17F72"
        let expectedSHA512 = "DDAF35A193617ABACC417349AE20413112E6FA4E89A97EA20A9EEEE64B55D39A"
            + "2192992A274FC1A836BA3C23A3FEEBBD454D4423643CE80E2A9AC94FA54CA49F"
        #expect(result == expectedMD5 + "|" + expectedSHA512)
    }

    @Test func hmacSHA1MatchesKnownVector() throws {
        let context = Self.makeContext()
        let message = Array("The quick brown fox jumps over the lazy dog".utf8)
        let result = try Self.evaluate(
            """
            var Mac = Packages.javax.crypto.Mac;
            var mac = Mac.getInstance('HmacSHA1');
            mac.init(new Packages.javax.crypto.spec.SecretKeySpec([107, 101, 121], 'HmacSHA1'));
            Packages.java.util.Base64.getEncoder().encodeToString(mac.doFinal(\(Self.signedList(message))));
            """,
            in: context
        )
        #expect(result == "3nybhbi3iqa8ino29wqQcBydtNk=")
    }

    @Test func gzipStreamsRoundTripJavaBytes() throws {
        let context = Self.makeContext()
        let result = try Self.evaluate(
            """
            var Charset = Packages.java.nio.charset.Charset;
            var output = new Packages.java.io.ByteArrayOutputStream();
            var gzip = new Packages.java.util.zip.GZIPOutputStream(output);
            var plain = new Packages.java.lang.String('压缩-ok').getBytes(Charset.forName('UTF-8'));
            gzip.write(plain, 0, plain.length);
            gzip.close();
            var compressed = output.toByteArray();
            var reader = new Packages.java.io.BufferedReader(
                new Packages.java.io.InputStreamReader(
                    new Packages.java.util.zip.GZIPInputStream(
                        new Packages.java.io.ByteArrayInputStream(compressed)
                    ),
                    'UTF-8'
                )
            );
            var line = reader.readLine();
            ((compressed[0] & 255) === 31 && (compressed[1] & 255) === 139 && compressed.length > 10)
                + '|' + String(line);
            """,
            in: context
        )
        #expect(result == "true|压缩-ok")
    }

    @Test func gzipExpansionCannotExceedTheByteLimitOnItsFinalChunk() throws {
        let compressed = try Self.evaluate(
            """
            var output = new Packages.java.io.ByteArrayOutputStream();
            var gzip = new Packages.java.util.zip.GZIPOutputStream(output);
            gzip.write(new Array(256).fill(65));
            gzip.close();
            output.toByteArray().join(',');
            """,
            in: Self.makeContext(maximumBytes: 1_024)
        )
        let result = try Self.evaluate(
            """
            (function() {
                try {
                    new Packages.java.util.zip.GZIPInputStream(
                        new Packages.java.io.ByteArrayInputStream([\(compressed)]));
                    return 'accepted';
                } catch (error) {
                    return String(error);
                }
            })();
            """,
            in: Self.makeContext(maximumBytes: 128)
        )
        #expect(result.contains("invalid gzip stream"))
    }

    @Test func httpURLConnectionBridgesIntoTheRequestHandler() throws {
        let recorder = RequestRecorder()
        let context = Self.makeContext { method, url, body, headers, timeout in
            recorder.append(method: method, url: url, body: body, headers: headers, timeout: timeout)
            if url.contains("missing") {
                return HTTPResponse(
                    data: Data("missing body".utf8),
                    statusCode: 404,
                    headers: ["Content-Type": "text/plain"],
                    finalURL: URL(string: url) ?? URL(fileURLWithPath: "/")
                )
            }
            return HTTPResponse(
                data: Data("hello-body".utf8),
                statusCode: 200,
                headers: ["Content-Type": "text/plain; charset=utf-8"],
                finalURL: URL(string: url) ?? URL(fileURLWithPath: "/")
            )
        }
        let result = try Self.evaluate(
            """
            var URLClass = Packages.java.net.URL;
            var Charset = Packages.java.nio.charset.Charset;
            function readAll(stream) {
                var reader = new Packages.java.io.BufferedReader(
                    new Packages.java.io.InputStreamReader(stream, 'UTF-8')
                );
                return String(reader.readLine());
            }
            var connection = new URLClass('https://example.com/ok').openConnection();
            connection.setRequestMethod('GET');
            connection.setRequestProperty('X-Token', 'abc');
            connection.setConnectTimeout(20000);
            connection.setReadTimeout(25000);
            var code = connection.getResponseCode();
            var contentType = connection.getHeaderField('content-type');
            var body = readAll(connection.getInputStream());
            var post = new URLClass('https://example.com/post').openConnection();
            post.setRequestMethod('POST');
            post.setDoOutput(true);
            var payload = new Packages.java.lang.String('field=value').getBytes(Charset.forName('UTF-8'));
            var output = post.getOutputStream();
            output.write(payload, 0, payload.length);
            output.flush();
            output.close();
            var postCode = post.getResponseCode();
            var missing = new URLClass('https://example.com/missing').openConnection();
            var missingCode = missing.getResponseCode();
            var missingBody = readAll(missing.getErrorStream());
            var threw = false;
            try { missing.getInputStream(); } catch (error) { threw = true; }
            [code, String(contentType), body, postCode, missingCode, missingBody, threw].join('|');
            """,
            in: context
        )
        #expect(result == "200|text/plain; charset=utf-8|hello-body|200|404|missing body|true")
        let records = recorder.all
        #expect(records.count == 3)
        #expect(records[0].method == "GET")
        #expect(records[0].url == "https://example.com/ok")
        #expect(records[0].headers["X-Token"] == "abc")
        #expect(records[0].timeout == 25)
        #expect(records[1].method == "POST")
        #expect(records[1].body.map { String(decoding: $0, as: UTF8.self) } == "field=value")
        #expect(records[2].url == "https://example.com/missing")
    }

    @Test func packageSurfaceIsAnExplicitAllowlist() throws {
        let context = Self.makeContext()
        let result = try Self.evaluate(
            """
            var rejected = 0;
            try { new JavaImporter(Packages.java.io.File); } catch (error) { rejected += 1; }
            var importer = new JavaImporter(Packages.java.io, Packages.java.util);
            try { importer.importPackage(Packages.java.lang.Runtime); } catch (error) { rejected += 1; }
            var names = [
                typeof Packages.java.lang.Runtime,
                typeof Packages.java.io.File,
                Object.isFrozen(Packages),
                typeof Packages.java.util.zip.GZIPInputStream,
                typeof Packages.java.math.BigInteger,
                typeof Packages.java.security.MessageDigest,
                typeof Packages.java.nio.charset.Charset,
                typeof importer.ByteArrayOutputStream
            ];
            rejected + '|' + names.join(',');
            """,
            in: context
        )
        #expect(result == "2|undefined,undefined,true,function,function,function,function,function")
    }

    @Test func bigIntegerMirrorsJavaSemantics() throws {
        let context = Self.makeContext()
        let modulus = "F488FD584E49DBCD20B49DE49107366B336C380D451D0F7C88B31C7C5B2D8EF6"
            + "F3C923C043F0A55B188D8EBB558CB85D38D334FD7C175743A31D186CDE33212CB5"
            + "2AFF3CE1B1294018118D7C84A70A72D686C40319C807297ACA950CD9969FABD00A5"
            + "09B0246D3083D66A45D419F9C7CBD894B221926BAABA25EC355E92F78C7"
        let result = try Self.evaluate(
            """
            var BigInteger = Packages.java.math.BigInteger;
            var modulus = new BigInteger('\(modulus)', 16);
            var base = new BigInteger('2', 16);
            var exponent = new BigInteger('37AFE1B9A3F9D3F5F3E7C1A2B5D9E4F60718293A4B5C6D7E8F90123456789ABC', 16);
            var shared = base.modPow(exponent, modulus);
            var reparsed = new BigInteger(shared.toString(16), 16);
            var values = [
                shared.compareTo(reparsed) === 0,
                new BigInteger('80', 16).toByteArray().join(','),
                new BigInteger('2', 10).modPow(new BigInteger('10', 10), new BigInteger('1000', 10)).toString(10),
                new BigInteger('1000', 16).subtract(BigInteger.ONE).toString(16),
                new BigInteger('-5', 10).mod(new BigInteger('3', 10)).toString(10),
                new BigInteger('100000001', 16).intValue()
            ];
            values.join('|');
            """,
            in: context
        )
        #expect(result == "true|0,-128|24|fff|1|1")
    }

    @Test func buildOutputsAndArraysMatchJavaRangeRules() throws {
        let context = Self.makeContext()
        let result = try Self.evaluate(
            """
            var output = new Packages.java.io.ByteArrayOutputStream();
            output.write([1, 2]);
            output.write([3, 4], 1, 1);
            var source = [-1, 2];
            var padded = Packages.java.util.Arrays.copyOfRange(source, 0, 4);
            var rejected = false;
            try { Packages.java.util.Arrays.copyOfRange(source, -1, 2); } catch (error) { rejected = true; }
            var invalidBase64 = false;
            try { Packages.java.util.Base64.getDecoder().decode('***'); } catch (error) { invalidBase64 = true; }
            [
                output.toByteArray().join(','),
                padded.join(','),
                rejected,
                invalidBase64,
                Packages.java.util.Base64.getEncoder().encodeToString([104, 105]),
                Packages.java.util.Base64.getDecoder().decode('//4=').join(',')
            ].join('|');
            """,
            in: context
        )
        #expect(result == "1,2,4|-1,2,0,0|true|true|aGk=| -1,-2".replacingOccurrences(of: " ", with: ""))
    }

    @Test func uuidAndSecureRandomProduceJavaShapes() throws {
        let context = Self.makeContext()
        let result = try Self.evaluate(
            """
            var seed = new Packages.java.security.SecureRandom().generateSeed(16);
            var uuid = String(Packages.java.util.UUID.randomUUID());
            var pattern = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
            (seed.length === 16) + '|' + pattern.test(uuid);
            """,
            in: context
        )
        #expect(result == "true|true")
    }
}
