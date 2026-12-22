import CoreML
import CryptoKit
import Foundation

/// Acquires and caches the Core ML models: download-on-first-launch with resume + SHA-256
/// verification, compile to `.mlmodelc`, and store the compiled artifact in Application
/// Support keyed by model version (so subsequent launches skip both download and the
/// multi-second compile). Storing in Application Support — not Caches — keeps the OS from
/// purging it under disk pressure and forcing a surprise re-download.
public actor ModelStore {

    public enum ModelError: UserFacingError {
        case offline
        case http(Int)
        case verificationFailed(model: String, expected: String, got: String)
        case compileFailed(model: String, underlying: String)
        case diskFull

        public var description: String {
            switch self {
            case .offline: return "No internet connection — models are required on first launch."
            case .http(let code): return "Model download failed (HTTP \(code))."
            case .verificationFailed(let m, _, _): return "Downloaded \(m) failed integrity check."
            case .compileFailed(let m, let u): return "Could not compile \(m): \(u)."
            case .diskFull: return "Not enough disk space to install the models."
            }
        }
    }

    private let session: URLSession
    private let modelsRoot: URL
    private let fileManager = FileManager.default

    /// - Parameter root: base directory for model storage. Defaults to
    ///   `Application Support/<bundle-id>/Models`. Tests inject a temp directory.
    public init(root: URL? = nil, session: URLSession = .shared) {
        self.session = session
        if let root {
            self.modelsRoot = root
        } else {
            let appSupport = (try? FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            )) ?? FileManager.default.temporaryDirectory
            let bundleID = Bundle.main.bundleIdentifier ?? "com.alecf.PhotoRestore"
            self.modelsRoot = appSupport.appendingPathComponent(bundleID, isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
        }
    }

    // MARK: - Public API

    /// Whether every registered model is already compiled and cached (nothing to download).
    public func isReady() -> Bool {
        ModelRegistry.all.allSatisfy { fileManager.fileExists(atPath: compiledURL(for: $0).path) }
    }

    /// Return the compiled `.mlmodelc` URL for a model, downloading + compiling it if needed.
    public func compiledModel(
        for spec: ModelSpec,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let target = compiledURL(for: spec)
        if fileManager.fileExists(atPath: target.path) { return target }

        let raw = try await download(spec, onProgress: onProgress)
        try verify(raw, spec: spec)

        let compiled = try await compile(raw, spec: spec)
        try install(compiled, to: target)
        try? fileManager.removeItem(at: raw)   // compiled artifact is what we load; reclaim space
        return target
    }

    /// Install models from a local directory (offline side-load / development), compiling +
    /// caching any not present yet. The directory must contain files named per each
    /// `ModelSpec.fileName`; each is SHA-256-verified before compiling. Missing files are
    /// skipped. Returns the names of models that are now ready.
    @discardableResult
    public func importLocalModels(from directory: URL) async throws -> [String] {
        var ready: [String] = []
        for spec in ModelRegistry.all {
            let target = compiledURL(for: spec)
            if fileManager.fileExists(atPath: target.path) { ready.append(spec.name); continue }
            let src = directory.appendingPathComponent(spec.fileName)
            guard fileManager.fileExists(atPath: src.path) else { continue }
            try verify(src, spec: spec)
            let compiled = try await compile(src, spec: spec)
            try install(compiled, to: target)
            ready.append(spec.name)
        }
        return ready
    }

    /// Compiled `.mlmodelc` URLs for all models (call only when `isReady()`).
    public func compiledURLs() -> (esrgan: URL, gfpgan: URL, parse: URL) {
        (compiledURL(for: ModelRegistry.realESRGAN),
         compiledURL(for: ModelRegistry.gfpgan),
         compiledURL(for: ModelRegistry.faceParsing))
    }

    private func compile(_ raw: URL, spec: ModelSpec) async throws -> URL {
        do { return try await Self.compileModel(at: raw) }
        catch { throw ModelError.compileFailed(model: spec.name, underlying: "\(error)") }
    }

    /// An `.mlpackage` is a directory, so it's published as a zip of `<name>.mlpackage` named
    /// `<name>.mlpkgz`. Not `.zip`: Safari unzips downloaded `.zip` files by default and deletes
    /// the archive, which would leave a user installing from a folder without the pinned file.
    public static let packageArchiveExtension = "mlpkgz"

    /// Compile a model file to a temporary `.mlmodelc`, unpacking a `.mlpkgz` first.
    public static func compileModel(at url: URL) async throws -> URL {
        guard url.pathExtension == packageArchiveExtension else {
            return try await MLModel.compileModel(at: url)
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await unzip(url, into: dir)
        let package = url.deletingPathExtension().appendingPathExtension("mlpackage").lastPathComponent
        return try await MLModel.compileModel(at: dir.appendingPathComponent(package))
    }

    private struct UnzipError: Error, CustomStringConvertible {
        let description: String
    }

    private static func unzip(_ archive: URL, into dir: URL) async throws {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", archive.path, dir.path]
        let stderr = Pipe()
        ditto.standardError = stderr
        let status: Int32 = try await withCheckedThrowingContinuation { done in
            ditto.terminationHandler = { done.resume(returning: $0.terminationStatus) }
            do { try ditto.run() } catch { done.resume(throwing: error) }
        }
        guard status == 0 else {
            let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw UnzipError(description: "unzipping \(archive.lastPathComponent) failed: \(message)")
        }
    }

    private func install(_ compiled: URL, to target: URL) throws {
        try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.removeItem(at: target)
        try fileManager.moveItem(at: compiled, to: target)
    }

    /// Delete compiled models and raw downloads the registry no longer uses, such as the previous
    /// version after a model update. Only touches this store's own `compiled/` and `raw/` folders.
    public func removeStaleModels() {
        let compiledRoot = modelsRoot.appendingPathComponent("compiled", isDirectory: true)
        let current = Set(ModelRegistry.all.map { compiledURL(for: $0).standardizedFileURL.path })
        for versionDir in contents(of: compiledRoot) {
            for model in contents(of: versionDir) where !current.contains(model.standardizedFileURL.path) {
                try? fileManager.removeItem(at: model)
            }
            if contents(of: versionDir).isEmpty { try? fileManager.removeItem(at: versionDir) }
        }
        let rawRoot = modelsRoot.appendingPathComponent("raw", isDirectory: true)
        let currentRaw = Set(ModelRegistry.all.map(\.fileName))
        for file in contents(of: rawRoot) where !currentRaw.contains(file.lastPathComponent) {
            try? fileManager.removeItem(at: file)
        }
    }

    private func contents(of directory: URL) -> [URL] {
        (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    /// Ensure all registered models are present, reporting overall progress weighted by size.
    public func ensureAll(onProgress: (@Sendable (Double) -> Void)? = nil) async throws {
        let total = Double(ModelRegistry.totalBytes)
        var completedBytes = 0.0
        for spec in ModelRegistry.all {
            let weight = Double(spec.sizeBytes)
            let base = completedBytes   // immutable capture for the @Sendable progress closure
            _ = try await compiledModel(for: spec) { fraction in
                onProgress?((base + fraction * weight) / total)
            }
            completedBytes += weight
            onProgress?(completedBytes / total)
        }
    }

    // MARK: - Paths

    func compiledURL(for spec: ModelSpec) -> URL {
        modelsRoot
            .appendingPathComponent("compiled/v\(spec.version)", isDirectory: true)
            .appendingPathComponent("\(spec.name).mlmodelc", isDirectory: true)
    }

    private func rawURL(for spec: ModelSpec) -> URL {
        modelsRoot.appendingPathComponent("raw", isDirectory: true).appendingPathComponent(spec.fileName)
    }

    // MARK: - Download (streaming, resumable, with progress)

    private func download(_ spec: ModelSpec, onProgress: (@Sendable (Double) -> Void)?) async throws -> URL {
        let dest = rawURL(for: spec)
        try fileManager.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Resume: if a partial file exists, continue from its byte offset via a Range request.
        let existing = (try? fileManager.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? nil
        var resumeFrom = existing ?? 0
        // A file at (or past) full size can't be resumed: a Range request past the end gets HTTP
        // 416. Keep it if it's the finished download (the app quit before verifying); anything
        // else is stale, so start over rather than failing the user's download.
        if resumeFrom >= spec.sizeBytes {
            if (try? verify(dest, spec: spec)) != nil {
                onProgress?(1.0)
                return dest
            }
            try? fileManager.removeItem(at: dest)
            resumeFrom = 0
        }
        let remote = ModelRegistry.remoteURL(for: spec)

        var request = URLRequest(url: remote)
        if resumeFrom > 0 { request.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range") }

        let bytesStream: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytesStream, response) = try await session.bytes(for: request)
        } catch {
            if (error as? URLError)?.code == .notConnectedToInternet { throw ModelError.offline }
            throw error
        }

        guard let http = response as? HTTPURLResponse else { throw ModelError.http(0) }
        // 206 = resumed partial; 200 = full (server ignored Range → start over).
        let appending = http.statusCode == 206 && resumeFrom > 0
        guard http.statusCode == 200 || http.statusCode == 206 else {
            throw ModelError.http(http.statusCode)
        }
        if !appending { try? fileManager.removeItem(at: dest) }
        if !fileManager.fileExists(atPath: dest.path) {
            fileManager.createFile(atPath: dest.path, contents: nil)
        }

        let handle = try FileHandle(forWritingTo: dest)
        defer { try? handle.close() }
        if appending { try handle.seekToEnd() }

        let expected = Double(spec.sizeBytes)
        var written = Double(appending ? resumeFrom : 0)
        var buffer = Data()
        buffer.reserveCapacity(1 << 20)

        do {
            for try await byte in bytesStream {
                buffer.append(byte)
                if buffer.count >= (1 << 20) {
                    try handle.write(contentsOf: buffer)
                    written += Double(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    onProgress?(min(written / expected, 1.0))
                }
            }
            if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
            onProgress?(1.0)
        } catch {
            if (error as? URLError)?.code == .notConnectedToInternet { throw ModelError.offline }
            throw error
        }
        return dest
    }

    // MARK: - Verify

    func verify(_ url: URL, spec: ModelSpec) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while case let chunk = handle.readData(ofLength: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == spec.sha256 else {
            try? fileManager.removeItem(at: url)   // drop the bad file so a retry re-downloads
            throw ModelError.verificationFailed(model: spec.name, expected: spec.sha256, got: digest)
        }
    }
}
