import Foundation
import XCTest
import zlib
@testable import Whispy

final class ModelDownloadHelperTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whispy-macos-dl-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        MacMockDownloadURLProtocol.handlers = [:]
    }

    override func tearDownWithError() throws {
        MacMockDownloadURLProtocol.handlers = [:]
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testStreamingGunzipDecompressesMultiChunkPayload() throws {
        var original = Data("TZF3".utf8)
        for i in 0..<40_000 {
            original.append(UInt8((i * 29 + 7) & 0xFF))
        }
        let compressed = try gzipCompress(original)
        XCTAssertEqual(compressed[0], 0x1F)
        XCTAssertEqual(compressed[1], 0x8B)

        let decoded = try ModelDownloadHelper.gunzipData(compressed, filename: "en-ru-uk.tzf", chunkSize: 13)
        XCTAssertEqual(decoded, original)
    }

    func testIsValidModelOnDiskRejectsPoisonedGzipAndMissingVAD() throws {
        let validTZF = Data("TZF3".utf8) + Data(repeating: 0x11, count: 2_048)
        let poisonedGzipTZF = try gzipCompress(validTZF)
        let validONNX = Data([0x08, 0x07, 0x12, 0x07]) + Data(repeating: 0x22, count: 2_048)

        let tzfURL = tempDir.appendingPathComponent("en-ru-uk.tzf")
        let vadURL = tempDir.appendingPathComponent("silero_vad.onnx")

        try poisonedGzipTZF.write(to: tzfURL)
        try validONNX.write(to: vadURL)
        XCTAssertFalse(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))

        try validTZF.write(to: tzfURL)
        try FileManager.default.removeItem(at: vadURL)
        XCTAssertFalse(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))

        try validONNX.write(to: vadURL)
        XCTAssertTrue(ModelDownloadHelper.isValidModelOnDisk(localFilename: "en-ru-uk.tzf", isTinyASR: true, in: tempDir))
    }

    func testMultiFileTinyASRDownloadStreamsProgressAndGunzipsCompanions() async throws {
        let tzfPayload = Data("TZF3".utf8) + Data(repeating: 0x33, count: 32_768)
        let vadPayload = Data([0x08, 0x07, 0x12, 0x07]) + Data(repeating: 0x44, count: 8_192)
        let parPayload = Data("TPAR".utf8) + Data(repeating: 0x55, count: 2_048)

        let url1 = URL(string: "https://mock.whispy.local/en-ru-uk.tzf.gz")!
        let url2 = URL(string: "https://mock.whispy.local/silero_vad.onnx.gz")!
        let url3 = URL(string: "https://mock.whispy.local/tinypar.tpar.gz")!

        let gz1 = try gzipCompress(tzfPayload)
        let gz2 = try gzipCompress(vadPayload)
        let gz3 = try gzipCompress(parPayload)

        MacMockDownloadURLProtocol.handlers[url1] = (200, gz1)
        MacMockDownloadURLProtocol.handlers[url2] = (200, gz2)
        MacMockDownloadURLProtocol.handlers[url3] = (200, gz3)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MacMockDownloadURLProtocol.self]

        let lock = NSLock()
        var progressSamples: [Double] = []

        try await ModelDownloadHelper.downloadItems(
            [
                ModelDownloadItem(url: url1, localFilename: "en-ru-uk.tzf", expectedCompressedBytes: Int64(gz1.count), isOptional: false, validator: .tinyASRTZF),
                ModelDownloadItem(url: url2, localFilename: "silero_vad.onnx", expectedCompressedBytes: Int64(gz2.count), isOptional: false, validator: .sileroONNX),
                ModelDownloadItem(url: url3, localFilename: "tinypar.tpar", expectedCompressedBytes: Int64(gz3.count), isOptional: true, validator: .tinyASRTPar),
            ],
            to: tempDir,
            configuration: cfg,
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
        XCTAssertTrue(progressSamples.contains(where: { $0 > 0.0 && $0 < 1.0 }))
        XCTAssertEqual(progressSamples.last, 1.0)
    }

    private func gzipCompress(_ data: Data) throws -> Data {
        var stream = z_stream()
        XCTAssertEqual(
            deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)),
            Z_OK
        )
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

private final class MacMockDownloadURLProtocol: URLProtocol {
    static var handlers: [URL: (Int, Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let (code, data) = Self.handlers[url] else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(data.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunkSize = max(64, data.count / 4)
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
