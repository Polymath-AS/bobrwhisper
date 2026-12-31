import Foundation
import XCTest
import zlib
@testable import Whispy

final class ModelDownloadHelperTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whispy-model-dl-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        MockDownloadURLProtocol.handlers = [:]
    }

    override func tearDownWithError() throws {
        MockDownloadURLProtocol.handlers = [:]
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Streaming Gunzip Tests

    func testStreamingGunzipDecompressesMultiChunkPayloadExactly() throws {
        var original = Data("TZF3".utf8)
        for i in 0..<40_000 {
            original.append(UInt8((i * 31 + 17) & 0xFF))
        }
        let compressed = try gzipCompress(original)
        XCTAssertEqual(compressed[0], 0x1F)
        XCTAssertEqual(compressed[1], 0x8B)

        // Verify tiny chunks (7 bytes) as well as standard 16 KB chunks
        let smallChunkResult = try ModelDownloadHelper.gunzipData(compressed, filename: "en-ru-uk.tzf", chunkSize: 7)
        XCTAssertEqual(smallChunkResult, original)

        let normalChunkResult = try ModelDownloadHelper.gunzipData(compressed, filename: "en-ru-uk.tzf", chunkSize: 16_384)
        XCTAssertEqual(normalChunkResult, original)
    }

    func testStreamingGunzipHandlesConcatenatedMembers() throws {
        let part1 = Data("TZF3".utf8) + Data(repeating: 0x41, count: 2_048)
        let part2 = Data(repeating: 0x42, count: 2_048)
        let combinedGzip = try gzipCompress(part1) + gzipCompress(part2)

        let output = try ModelDownloadHelper.gunzipData(combinedGzip, filename: "multi.tzf", chunkSize: 512)
        XCTAssertEqual(output, part1 + part2)
    }

    func testStreamingGunzipRejectsTruncatedStream() throws {
        let payload = Data("TZF3".utf8) + Data(repeating: 0x55, count: 4_096)
        let compressed = try gzipCompress(payload)
        let truncated = compressed.prefix(compressed.count / 2)

        XCTAssertThrowsError(try ModelDownloadHelper.gunzipData(Data(truncated), filename: "broken.tzf")) { error in
            guard case ModelDownloadError.gunzipFailed = error else {
                XCTFail("Expected gunzipFailed, got \(error)")
                return
            }
        }
    }

    // MARK: - On-Disk Validation Tests

    func testIsValidModelOnDiskRejectsPoisonedGzipAndMissingVAD() throws {
        let validTZF = Data("TZF3".utf8) + Data(repeating: 0x11, count: 2_048)
        let poisonedGzipTZF = try gzipCompress(validTZF)
        let validONNX = Data([0x08, 0x07, 0x12, 0x07]) + Data(repeating: 0x22, count: 2_048)
        let htmlError = Data("<html><body>404 Not Found</body></html>".utf8) + Data(repeating: 0x20, count: 2_048)

        let tzfURL = tempDir.appendingPathComponent("en-ru-uk.tzf")
        let vadURL = tempDir.appendingPathComponent("silero_vad.onnx")

        // 1. Neither file present -> invalid
        XCTAssertFalse(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))

        // 2. Poisoned Build 3 raw-gzip en-ru-uk.tzf + valid VAD -> invalid!
        try poisonedGzipTZF.write(to: tzfURL)
        try validONNX.write(to: vadURL)
        XCTAssertFalse(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))

        // 3. Valid TZF3 + missing VAD -> invalid!
        try validTZF.write(to: tzfURL)
        try FileManager.default.removeItem(at: vadURL)
        XCTAssertFalse(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))

        // 4. Valid TZF3 + HTML error VAD -> invalid!
        try htmlError.write(to: vadURL)
        XCTAssertFalse(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))

        // 5. Valid TZF3 + poisoned gzip VAD -> invalid!
        try gzipCompress(validONNX).write(to: vadURL)
        XCTAssertFalse(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))

        // 6. Valid TZF3 + valid ONNX -> valid (even without optional tinypar.tpar)!
        try validONNX.write(to: vadURL)
        XCTAssertTrue(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))
    }

    func testTinyASRDownloadPlanIncludesRequiredAndOptionalCompanions() {
        let primaryURL = URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/en-ru-uk.tzf.gz")!
        let items = ModelDownloadHelper.downloadItems(
            primaryURL: primaryURL,
            localFilename: "en-ru-uk.tzf",
            sizeBytes: 38_000_000,
            isTinyASR: true
        )

        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0].localFilename, "en-ru-uk.tzf")
        XCTAssertFalse(items[0].isOptional)
        XCTAssertEqual(items[0].validator, .tinyASRTZF)

        XCTAssertEqual(items[1].localFilename, "silero_vad.onnx")
        XCTAssertFalse(items[1].isOptional)
        XCTAssertEqual(items[1].validator, .sileroONNX)

        XCTAssertEqual(items[2].localFilename, "tinypar.tpar")
        XCTAssertTrue(items[2].isOptional)
        XCTAssertEqual(items[2].validator, .tinyASRTPar)
    }

    // MARK: - End-to-End Streaming Download + Gunzip + Progress + Error Tests

    func testMultiFileTinyASRDownloadStreamsProgressGunzipsAndOverwritesPoisonedFile() async throws {
        let tzfPayload = Data("TZF3".utf8) + Data(repeating: 0x33, count: 65_536)
        let vadPayload = Data([0x08, 0x07, 0x12, 0x07]) + Data(repeating: 0x44, count: 16_384)
        let parPayload = Data("TPAR".utf8) + Data(repeating: 0x55, count: 4_096)

        let tzfGZ = try gzipCompress(tzfPayload)
        let vadGZ = try gzipCompress(vadPayload)
        let parGZ = try gzipCompress(parPayload)

        // Pre-populate poisoned Build 3 raw-gzip file to verify clean overwrite
        try tzfGZ.write(to: tempDir.appendingPathComponent("en-ru-uk.tzf"))
        XCTAssertFalse(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))

        let url1 = URL(string: "https://mock.whispy.local/en-ru-uk.tzf.gz")!
        let url2 = URL(string: "https://mock.whispy.local/silero_vad.onnx.gz")!
        let url3 = URL(string: "https://mock.whispy.local/tinypar.tpar.gz")!

        MockDownloadURLProtocol.handlers[url1] = .success(statusCode: 200, data: tzfGZ)
        MockDownloadURLProtocol.handlers[url2] = .success(statusCode: 200, data: vadGZ)
        MockDownloadURLProtocol.handlers[url3] = .success(statusCode: 200, data: parGZ)

        let items = [
            ModelDownloadItem(url: url1, localFilename: "en-ru-uk.tzf", expectedCompressedBytes: Int64(tzfGZ.count), isOptional: false, validator: .tinyASRTZF),
            ModelDownloadItem(url: url2, localFilename: "silero_vad.onnx", expectedCompressedBytes: Int64(vadGZ.count), isOptional: false, validator: .sileroONNX),
            ModelDownloadItem(url: url3, localFilename: "tinypar.tpar", expectedCompressedBytes: Int64(parGZ.count), isOptional: true, validator: .tinyASRTPar),
        ]

        let lock = NSLock()
        var progressSamples: [Double] = []

        try await ModelDownloadHelper.downloadItems(
            items,
            to: tempDir,
            configuration: mockSessionConfiguration(),
            onProgress: { value in
                lock.lock()
                progressSamples.append(value)
                lock.unlock()
            }
        )

        XCTAssertTrue(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("en-ru-uk.tzf")), tzfPayload)
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("silero_vad.onnx")), vadPayload)
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("tinypar.tpar")), parPayload)

        // Verify progress advanced smoothly with non-zero intermediate values and finished at 1.0
        XCTAssertTrue(progressSamples.contains(where: { $0 > 0.0 && $0 < 1.0 }), "Expected intermediate progress samples, got \(progressSamples)")
        XCTAssertEqual(progressSamples.last, 1.0)

        // Verify no leftover .part files
        let entries = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(entries.contains(where: { $0.hasSuffix(".part") }))
    }

    func testDownloadRejectsHTTP404AndStillSucceedsIfOptionalThirdFileFails() async throws {
        let missingURL = URL(string: "https://mock.whispy.local/missing.tzf.gz")!
        MockDownloadURLProtocol.handlers[missingURL] = .success(statusCode: 404, data: Data("<html>Not Found</html>".utf8))

        let failingItem = [
            ModelDownloadItem(url: missingURL, localFilename: "en-ru-uk.tzf", expectedCompressedBytes: 1000, isOptional: false, validator: .tinyASRTZF),
        ]
        do {
            try await ModelDownloadHelper.downloadItems(
                failingItem,
                to: tempDir,
                configuration: mockSessionConfiguration(),
                onProgress: { _ in }
            )
            XCTFail("Expected HTTP 404 to throw")
        } catch let error as ModelDownloadError {
            XCTAssertEqual(error, .httpStatus(404, "missing.tzf.gz"))
        }

        // Now verify optional 3rd file failure still succeeds and emits a warning
        let tzfPayload = Data("TZF3".utf8) + Data(repeating: 0x66, count: 4_096)
        let vadPayload = Data([0x08, 0x07, 0x12, 0x07]) + Data(repeating: 0x77, count: 4_096)
        let tzfURL = URL(string: "https://mock.whispy.local/ok.tzf.gz")!
        let vadURL = URL(string: "https://mock.whispy.local/ok_vad.onnx.gz")!
        let parURL = URL(string: "https://mock.whispy.local/fail_par.tpar.gz")!

        MockDownloadURLProtocol.handlers[tzfURL] = .success(statusCode: 200, data: try gzipCompress(tzfPayload))
        MockDownloadURLProtocol.handlers[vadURL] = .success(statusCode: 200, data: try gzipCompress(vadPayload))
        MockDownloadURLProtocol.handlers[parURL] = .success(statusCode: 503, data: Data("Service Unavailable".utf8))

        let lock = NSLock()
        var warnings: [String] = []

        try await ModelDownloadHelper.downloadItems(
            [
                ModelDownloadItem(url: tzfURL, localFilename: "en-ru-uk.tzf", expectedCompressedBytes: 2_000, isOptional: false, validator: .tinyASRTZF),
                ModelDownloadItem(url: vadURL, localFilename: "silero_vad.onnx", expectedCompressedBytes: 2_000, isOptional: false, validator: .sileroONNX),
                ModelDownloadItem(url: parURL, localFilename: "tinypar.tpar", expectedCompressedBytes: 1_000, isOptional: true, validator: .tinyASRTPar),
            ],
            to: tempDir,
            configuration: mockSessionConfiguration(),
            onProgress: { _ in },
            onOptionalWarning: { warning in
                lock.lock()
                warnings.append(warning)
                lock.unlock()
            }
        )

        XCTAssertTrue(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("tinypar.tpar"))
    }

    // MARK: - Helpers

    private func mockSessionConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockDownloadURLProtocol.self]
        return cfg
    }

    private func gzipCompress(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            16 + MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        XCTAssertEqual(initStatus, Z_OK)
        defer { deflateEnd(&stream) }

        var output = Data()
        var outChunk = [UInt8](repeating: 0, count: 16_384)

        try data.withUnsafeBytes { rawIn in
            stream.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)

            var status: Int32 = Z_OK
            repeat {
                status = outChunk.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(rawOut.count)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = outChunk.count - Int(stream.avail_out)
                if produced > 0 {
                    output.append(contentsOf: outChunk.prefix(produced))
                }
            } while status == Z_OK

            if status != Z_STREAM_END {
                throw ModelDownloadError.gunzipFailed("compress", status)
            }
        }
        return output
    }
}

private final class MockDownloadURLProtocol: URLProtocol {
    enum StubResponse {
        case success(statusCode: Int, data: Data)
    }

    static var handlers: [URL: StubResponse] = [:]

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let stub = Self.handlers[url] else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        switch stub {
        case .success(let statusCode, let data):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(data.count)"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

            // Deliver in multiple chunks to verify streaming progress + streaming gunzip
            let chunkSize = max(64, data.count / 5)
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
                offset = end
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
