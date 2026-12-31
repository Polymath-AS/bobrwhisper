import Foundation
import os.log
import zlib

// MARK: - Download Errors

public enum ModelDownloadError: LocalizedError, Equatable {
    case httpStatus(Int, String)
    case emptyResponse(String)
    case gunzipFailed(String, Int32)
    case validationFailed(String, String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let code, let filename):
            return "HTTP \(code) downloading \(filename)"
        case .emptyResponse(let filename):
            return "Received an empty file while downloading \(filename)."
        case .gunzipFailed(let filename, let code):
            return "Failed to decompress \(filename) (zlib error \(code))."
        case .validationFailed(let filename, let reason):
            return "Downloaded \(filename) is invalid: \(reason)"
        case .cancelled:
            return "Download cancelled."
        }
    }
}

// MARK: - File Validation & Plan Specs

public enum ModelFileValidator: Equatable, Sendable {
    case tinyASRTZF
    case sileroONNX
    case tinyASRTPar
    case genericModel

    public func validateFile(at url: URL, filename: String) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw ModelDownloadError.validationFailed(filename, "file does not exist")
        }

        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        let minSize: Int64
        switch self {
        case .tinyASRTZF, .sileroONNX, .genericModel:
            minSize = 1_024
        case .tinyASRTPar:
            minSize = 64
        }

        guard size > minSize else {
            throw ModelDownloadError.validationFailed(
                filename,
                "file is too small (\(size) bytes)"
            )
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw ModelDownloadError.validationFailed(filename, "unable to read file header")
        }
        defer { try? handle.close() }

        let header = (try? handle.read(upToCount: 4)) ?? Data()
        let bytes = [UInt8](header)

        guard bytes.count >= 2 else {
            throw ModelDownloadError.validationFailed(filename, "file header is truncated")
        }

        // Reject raw gzip files unless destination itself is explicitly .gz
        if !filename.lowercased().hasSuffix(".gz"), bytes[0] == 0x1F, bytes[1] == 0x8B {
            throw ModelDownloadError.validationFailed(
                filename,
                "file is still gzip-compressed (1f 8b)"
            )
        }

        // Reject HTML/XML error pages saved from CDN/proxy responses
        if bytes[0] == 0x3C { // '<'
            throw ModelDownloadError.validationFailed(
                filename,
                "file appears to be an HTML/XML response instead of binary model data"
            )
        }

        switch self {
        case .tinyASRTZF:
            guard bytes.count >= 4 else {
                throw ModelDownloadError.validationFailed(filename, "missing TZF header")
            }
            let isTZF = bytes[0] == 0x54 // 'T'
                && bytes[1] == 0x5A      // 'Z'
                && bytes[2] == 0x46      // 'F'
                && bytes[3] >= 0x31      // '1'
                && bytes[3] <= 0x37      // '7'
            guard isTZF else {
                let hex = bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
                throw ModelDownloadError.validationFailed(
                    filename,
                    "expected TZF1..TZF7 header, found [\(hex)]"
                )
            }
        case .sileroONNX, .tinyASRTPar, .genericModel:
            break
        }
    }

    public func isValidFile(at url: URL, filename: String) -> Bool {
        do {
            try validateFile(at: url, filename: filename)
            return true
        } catch {
            return false
        }
    }
}

public struct ModelDownloadItem: Equatable, Sendable {
    public let url: URL
    public let localFilename: String
    public let expectedCompressedBytes: Int64
    public let isOptional: Bool
    public let validator: ModelFileValidator

    public init(
        url: URL,
        localFilename: String,
        expectedCompressedBytes: Int64,
        isOptional: Bool = false,
        validator: ModelFileValidator
    ) {
        self.url = url
        self.localFilename = localFilename
        self.expectedCompressedBytes = max(1, expectedCompressedBytes)
        self.isOptional = isOptional
        self.validator = validator
    }
}

// MARK: - Streaming Gzip Decompressor (RFC 1952, Multi-Member Capable)

public final class GzipStreamDecompressor {
    private var stream = z_stream()
    private var isInitialized = false
    private var memberFinished = false
    private var hasCompletedAnyMember = false
    private let filename: String

    public init(filename: String) throws {
        self.filename = filename
        let status = inflateInit2_(
            &stream,
            16 + MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else {
            throw ModelDownloadError.gunzipFailed(filename, status)
        }
        isInitialized = true
    }

    deinit {
        if isInitialized {
            inflateEnd(&stream)
            isInitialized = false
        }
    }

    public func decompress(chunk: Data, write: (Data) throws -> Void) throws {
        guard !chunk.isEmpty else { return }
        var outBuffer = [UInt8](repeating: 0, count: 65_536)

        try chunk.withUnsafeBytes { rawInput in
            guard let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress else { return }
            var offset = 0
            let total = chunk.count

            while offset < total {
                if memberFinished {
                    let resetStatus = inflateReset(&stream)
                    guard resetStatus == Z_OK else {
                        throw ModelDownloadError.gunzipFailed(filename, resetStatus)
                    }
                    memberFinished = false
                }

                let remaining = total - offset
                let stepCount = min(remaining, Int(uInt.max))
                stream.next_in = UnsafeMutablePointer(mutating: basePtr.advanced(by: offset))
                stream.avail_in = uInt(stepCount)

                repeat {
                    let status: Int32 = outBuffer.withUnsafeMutableBytes { rawOut in
                        guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else {
                            return Z_BUF_ERROR
                        }
                        stream.next_out = outPtr
                        stream.avail_out = uInt(rawOut.count)
                        return inflate(&stream, Z_NO_FLUSH)
                    }

                    let produced = outBuffer.count - Int(stream.avail_out)
                    if produced > 0 {
                        try write(Data(bytes: outBuffer, count: produced))
                    }

                    if status == Z_STREAM_END {
                        memberFinished = true
                        hasCompletedAnyMember = true
                        break
                    } else if status == Z_OK {
                        continue
                    } else if status == Z_BUF_ERROR && produced == 0 && stream.avail_in == 0 {
                        break
                    } else {
                        throw ModelDownloadError.gunzipFailed(filename, status)
                    }
                } while stream.avail_out == 0 || (stream.avail_in > 0 && !memberFinished)

                let consumed = stepCount - Int(stream.avail_in)
                offset += consumed
                if consumed == 0 && !memberFinished {
                    break
                }
            }
        }
    }

    public func finish() throws {
        guard hasCompletedAnyMember && memberFinished else {
            throw ModelDownloadError.gunzipFailed(filename, Z_DATA_ERROR)
        }
    }
}

// MARK: - Model Download Helper

public enum ModelDownloadHelper {
    private static let logger = Logger(subsystem: "com.whispy.download", category: "ModelDownloadHelper")

    public static let tinyASRVADFilename = "silero_vad.onnx"
    public static let tinyASRVADURL = URL(
        string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/silero_vad.onnx.gz"
    )!
    public static let tinyASRVADExpectedCompressedBytes: Int64 = 1_936_861

    public static let tinyASRTParFilename = "tinypar.tpar"
    public static let tinyASRTParURL = URL(
        string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/tinypar.tpar.gz"
    )!
    public static let tinyASRTParExpectedCompressedBytes: Int64 = 714_826

    public static let tinyASRTZFExpectedCompressedBytes: Int64 = 33_400_935

    public static func downloadItems(
        primaryURL: URL,
        localFilename: String,
        sizeBytes: UInt64,
        isTinyASR: Bool
    ) -> [ModelDownloadItem] {
        if isTinyASR {
            let tzfBytes = sizeBytes > 0 ? Int64(sizeBytes) : tinyASRTZFExpectedCompressedBytes
            return [
                ModelDownloadItem(
                    url: primaryURL,
                    localFilename: localFilename,
                    expectedCompressedBytes: min(tzfBytes, tinyASRTZFExpectedCompressedBytes),
                    isOptional: false,
                    validator: .tinyASRTZF
                ),
                ModelDownloadItem(
                    url: tinyASRVADURL,
                    localFilename: tinyASRVADFilename,
                    expectedCompressedBytes: tinyASRVADExpectedCompressedBytes,
                    isOptional: false,
                    validator: .sileroONNX
                ),
                ModelDownloadItem(
                    url: tinyASRTParURL,
                    localFilename: tinyASRTParFilename,
                    expectedCompressedBytes: tinyASRTParExpectedCompressedBytes,
                    isOptional: true,
                    validator: .tinyASRTPar
                ),
            ]
        }

        let expected = sizeBytes > 0 ? Int64(sizeBytes) : 50_000_000
        return [
            ModelDownloadItem(
                url: primaryURL,
                localFilename: localFilename,
                expectedCompressedBytes: expected,
                isOptional: false,
                validator: .genericModel
            ),
        ]
    }

    /// Validates all required on-disk model files, automatically rejecting poisoned
    /// raw-gzip files (e.g. Build 3's `en-ru-uk.tzf`) or missing TinyASR companions.
    public static func isValidModelOnDisk(
        localFilename: String,
        isTinyASR: Bool,
        in modelsDirectory: URL
    ) -> Bool {
        let primaryURL = modelsDirectory.appendingPathComponent(localFilename)
        if isTinyASR {
            guard ModelFileValidator.tinyASRTZF.isValidFile(at: primaryURL, filename: localFilename) else {
                return false
            }
            let vadURL = modelsDirectory.appendingPathComponent(tinyASRVADFilename)
            guard ModelFileValidator.sileroONNX.isValidFile(at: vadURL, filename: tinyASRVADFilename) else {
                return false
            }
            return true
        }
        return ModelFileValidator.genericModel.isValidFile(at: primaryURL, filename: localFilename)
    }

    /// All local filenames owned by a model (used when removing a model cleanly).
    public static func ownedFilenames(localFilename: String, isTinyASR: Bool) -> [String] {
        if isTinyASR {
            return [localFilename, tinyASRVADFilename, tinyASRTParFilename]
        }
        return [localFilename]
    }

    /// Convenience streaming gunzip for in-memory testing and verification.
    public static func gunzipData(_ compressed: Data, filename: String = "stream.gz", chunkSize: Int = 16_384) throws -> Data {
        let decompressor = try GzipStreamDecompressor(filename: filename)
        var output = Data()
        let step = max(1, chunkSize)
        var offset = 0
        while offset < compressed.count {
            let end = min(offset + step, compressed.count)
            let chunk = compressed.subdata(in: offset..<end)
            try decompressor.decompress(chunk: chunk) { bytes in
                output.append(bytes)
            }
            offset = end
        }
        try decompressor.finish()
        return output
    }

    /// Downloads one or more model files sequentially with smooth combined progress `0.0...1.0`,
    /// automatic streaming gunzip when `.gz` / `1f 8b` magic is detected, post-decompression
    /// validation, and atomic `.part` -> target replacement inside `modelsDirectory`.
    public static func downloadItems(
        _ items: [ModelDownloadItem],
        to modelsDirectory: URL,
        configuration: URLSessionConfiguration? = nil,
        onProgress: @escaping @Sendable (Double) -> Void,
        onOptionalWarning: (@Sendable (String) -> Void)? = nil
    ) async throws {
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        let totalEstimatedBytes = max(
            Int64(1),
            items.reduce(Int64(0)) { $0 + max(Int64(1), $1.expectedCompressedBytes) }
        )

        var completedEstimatedBytes: Int64 = 0
        onProgress(0.0)

        for item in items {
            try Task.checkCancellation()

            let itemWeight = Double(max(Int64(1), item.expectedCompressedBytes)) / Double(totalEstimatedBytes)
            let baseProgress = Double(completedEstimatedBytes) / Double(totalEstimatedBytes)

            do {
                try await downloadSingleItem(
                    item,
                    to: modelsDirectory,
                    configuration: configuration,
                    onFileProgress: { fileFraction in
                        let clamped = min(max(fileFraction, 0.0), 1.0)
                        let combined = min(0.999, baseProgress + clamped * itemWeight)
                        onProgress(combined)
                    }
                )
            } catch {
                if Task.isCancelled || isCancellationError(error) {
                    throw ModelDownloadError.cancelled
                }
                if item.isOptional {
                    let msg = "Optional companion \(item.localFilename) failed: \(error.localizedDescription)"
                    logger.warning("\(msg, privacy: .public)")
                    onOptionalWarning?(msg)
                } else {
                    throw error
                }
            }

            completedEstimatedBytes += max(Int64(1), item.expectedCompressedBytes)
            let afterProgress = min(1.0, Double(completedEstimatedBytes) / Double(totalEstimatedBytes))
            onProgress(afterProgress)
        }

        onProgress(1.0)
    }

    public static func downloadSingleItem(
        _ item: ModelDownloadItem,
        to modelsDirectory: URL,
        configuration: URLSessionConfiguration? = nil,
        onFileProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        let destinationURL = modelsDirectory.appendingPathComponent(item.localFilename)
        let partURL = modelsDirectory.appendingPathComponent(".\(item.localFilename).\(UUID().uuidString).part")

        let sessionConfig: URLSessionConfiguration
        if let configuration {
            sessionConfig = configuration
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.waitsForConnectivity = true
            cfg.timeoutIntervalForRequest = 60
            cfg.timeoutIntervalForResource = 600
            sessionConfig = cfg
        }

        let delegate = StreamingFileDownloadDelegate(
            item: item,
            partURL: partURL,
            destinationURL: destinationURL,
            onFileProgress: onFileProgress
        )
        let queue = OperationQueue()
        queue.name = "com.whispy.model-download.\(item.localFilename)"
        queue.maxConcurrentOperationCount = 1

        let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: queue)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.start(session: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    public static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let downloadError = error as? ModelDownloadError, downloadError == .cancelled {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}

// MARK: - Delegate-Only Streaming Data Task (Smooth Real-Time Progress + Streaming Gunzip)

private final class StreamingFileDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let item: ModelDownloadItem
    private let partURL: URL
    private let destinationURL: URL
    private let onFileProgress: @Sendable (Double) -> Void

    private let stateLock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var isCancelled = false

    private var fileHandle: FileHandle?
    private var headerProbe = Data()
    private var streamModeDecided = false
    private var decompressor: GzipStreamDecompressor?

    private var expectedBytes: Int64 = -1
    private var receivedBytes: Int64 = 0
    private var writtenOutputBytes: Int64 = 0
    private var lastReportedFraction: Double = -1
    private var lastReportTime: CFAbsoluteTime = 0
    private var streamFailure: Error?

    init(
        item: ModelDownloadItem,
        partURL: URL,
        destinationURL: URL,
        onFileProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.item = item
        self.partURL = partURL
        self.destinationURL = destinationURL
        self.onFileProgress = onFileProgress
    }

    func start(session: URLSession, continuation: CheckedContinuation<Void, Error>) {
        var shouldCancelImmediately = false
        stateLock.lock()
        self.session = session
        self.continuation = continuation
        if isCancelled {
            shouldCancelImmediately = true
        } else {
            var request = URLRequest(url: item.url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            // Request raw stream without implicit gzip content-encoding mutations when downloading .gz
            let task = session.dataTask(with: request)
            self.dataTask = task
            task.resume()
        }
        stateLock.unlock()

        if shouldCancelImmediately {
            cleanupPartFile()
            finish(with: .failure(ModelDownloadError.cancelled))
        }
    }

    func cancel() {
        stateLock.lock()
        isCancelled = true
        let task = dataTask
        let sess = session
        stateLock.unlock()

        task?.cancel()
        sess?.invalidateAndCancel()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let remoteName = item.url.lastPathComponent.isEmpty ? item.localFilename : item.url.lastPathComponent
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            streamFailure = ModelDownloadError.httpStatus(http.statusCode, remoteName)
            completionHandler(.cancel)
            return
        }

        expectedBytes = response.expectedContentLength > 0
            ? response.expectedContentLength
            : item.expectedCompressedBytes

        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: partURL.path) {
                try? fm.removeItem(at: partURL)
            }
            guard fm.createFile(atPath: partURL.path, contents: nil) else {
                throw ModelDownloadError.validationFailed(item.localFilename, "could not create staging file")
            }
            fileHandle = try FileHandle(forWritingTo: partURL)
            completionHandler(.allow)
        } catch {
            streamFailure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard streamFailure == nil else { return }
        guard !data.isEmpty else { return }

        receivedBytes += Int64(data.count)
        reportProgressIfNeeded(force: false)

        do {
            if !streamModeDecided {
                headerProbe.append(data)
                if headerProbe.count < 2 {
                    return
                }
                let buffered = headerProbe
                headerProbe.removeAll(keepingCapacity: false)
                try decideStreamModeAndProcess(buffered)
            } else {
                try processStreamChunk(data)
            }
        } catch {
            streamFailure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer {
            closeFileHandle()
            session.finishTasksAndInvalidate()
        }

        if let failure = streamFailure {
            cleanupPartFile()
            finish(with: .failure(failure))
            return
        }

        if let error {
            cleanupPartFile()
            if ModelDownloadHelper.isCancellationError(error) {
                finish(with: .failure(ModelDownloadError.cancelled))
            } else {
                finish(with: .failure(error))
            }
            return
        }

        do {
            // Flush any 1-byte stream that never reached the 2-byte probe threshold
            if !streamModeDecided && !headerProbe.isEmpty {
                let buffered = headerProbe
                headerProbe.removeAll(keepingCapacity: false)
                try decideStreamModeAndProcess(buffered)
            }

            if let decompressor {
                try decompressor.finish()
            }

            closeFileHandle()

            guard writtenOutputBytes > 0 else {
                cleanupPartFile()
                finish(with: .failure(ModelDownloadError.emptyResponse(item.localFilename)))
                return
            }

            try item.validator.validateFile(at: partURL, filename: item.localFilename)
            try atomicallyInstallPartFile()
            reportProgressIfNeeded(force: true)
            finish(with: .success(()))
        } catch {
            cleanupPartFile()
            finish(with: .failure(error))
        }
    }

    // MARK: Private Streaming Helpers

    private func decideStreamModeAndProcess(_ initialData: Data) throws {
        streamModeDecided = true
        let isGzipMagic = initialData.count >= 2
            && initialData[initialData.startIndex] == 0x1F
            && initialData[initialData.index(after: initialData.startIndex)] == 0x8B

        if isGzipMagic {
            decompressor = try GzipStreamDecompressor(filename: item.localFilename)
        }
        try processStreamChunk(initialData)
    }

    private func processStreamChunk(_ chunk: Data) throws {
        if let decompressor {
            try decompressor.decompress(chunk: chunk) { uncompressed in
                try self.writeOutput(uncompressed)
            }
        } else {
            try writeOutput(chunk)
        }
    }

    private func writeOutput(_ data: Data) throws {
        guard !data.isEmpty else { return }
        guard let handle = fileHandle else {
            throw ModelDownloadError.validationFailed(item.localFilename, "staging file handle closed")
        }
        try handle.write(contentsOf: data)
        writtenOutputBytes += Int64(data.count)
    }

    private func atomicallyInstallPartFile() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: partURL)
        } else {
            try fm.moveItem(at: partURL, to: destinationURL)
        }
    }

    private func closeFileHandle() {
        if let handle = fileHandle {
            try? handle.synchronize()
            try? handle.close()
            fileHandle = nil
        }
    }

    private func cleanupPartFile() {
        closeFileHandle()
        try? FileManager.default.removeItem(at: partURL)
    }

    private func reportProgressIfNeeded(force: Bool) {
        let denom = expectedBytes > 0 ? expectedBytes : item.expectedCompressedBytes
        let fraction: Double
        if force {
            fraction = 1.0
        } else if denom > 0 {
            fraction = min(0.99, Double(receivedBytes) / Double(denom))
        } else {
            fraction = min(0.99, Double(receivedBytes) / 50_000_000.0)
        }

        let now = CFAbsoluteTimeGetCurrent()
        if !force {
            let deltaFraction = abs(fraction - lastReportedFraction)
            let deltaTime = now - lastReportTime
            if deltaFraction < 0.004 && deltaTime < 0.05 {
                return
            }
        }
        lastReportedFraction = fraction
        lastReportTime = now
        onFileProgress(fraction)
    }

    private func finish(with result: Result<Void, Error>) {
        stateLock.lock()
        let cont = continuation
        continuation = nil
        dataTask = nil
        session = nil
        stateLock.unlock()

        cont?.resume(with: result)
    }
}
