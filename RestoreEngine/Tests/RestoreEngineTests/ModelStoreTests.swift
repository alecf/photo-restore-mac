import XCTest
import CoreML
import CryptoKit
@testable import RestoreEngine

final class ModelRegistryTests: XCTestCase {

    func testRegistryHasThreeModels() {
        XCTAssertEqual(ModelRegistry.all.count, 3)
        XCTAssertEqual(ModelRegistry.totalBytes,
                       ModelRegistry.all.reduce(0) { $0 + $1.sizeBytes })
    }

    func testRemoteURLAppendsFileName() {
        let original = ModelRegistry.baseURL
        defer { ModelRegistry.baseURL = original }
        ModelRegistry.baseURL = URL(string: "https://example.com/models/v1/")!
        let url = ModelRegistry.remoteURL(for: ModelRegistry.gfpgan)
        XCTAssertEqual(url.absoluteString, "https://example.com/models/v1/GFPGAN-ANE.mlmodel")
    }
}

final class ModelStoreTests: XCTestCase {

    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("modelstore-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testIsReadyFalseWhenEmpty() async throws {
        let store = ModelStore(root: try makeTempRoot())
        let ready = await store.isReady()
        XCTAssertFalse(ready)
    }

    /// The setup screen shows `localizedDescription`; it must be the store's own sentence.
    func testErrorsReadAsTheirDescription() {
        XCTAssertEqual(ModelStore.ModelError.diskFull.localizedDescription,
                       "Not enough disk space to install the models.")
    }

    func testCompiledURLEncodesVersionAndName() async throws {
        let root = try makeTempRoot()
        let store = ModelStore(root: root)
        let url = await store.compiledURL(for: ModelRegistry.realESRGAN)
        XCTAssertTrue(url.path.contains("/compiled/v1/"))
        XCTAssertTrue(url.lastPathComponent == "realesrgan-x4plus.mlmodelc")
    }

    func testVerifyPassesForMatchingHash() async throws {
        let root = try makeTempRoot()
        let store = ModelStore(root: root)
        let payload = Data("the quick brown fox".utf8)
        let file = root.appendingPathComponent("good.bin")
        try payload.write(to: file)
        let spec = ModelSpec(name: "t", fileName: "good.bin", sha256: sha256(of: payload),
                             sizeBytes: payload.count, version: "1")
        try await store.verify(file, spec: spec)   // must not throw
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    /// A raw file already at full size (the app quit after downloading, before verifying) must
    /// go straight to verify + compile. A Range request past its end would get HTTP 416.
    func testFullyDownloadedFileSkipsTheNetwork() async throws {
        let root = try makeTempRoot()
        let store = ModelStore(root: root)
        let payload = Data("not really a model".utf8)
        let spec = ModelSpec(name: "t", fileName: "t.mlmodel", sha256: sha256(of: payload),
                             sizeBytes: payload.count, version: "1")
        let raw = root.appendingPathComponent("raw", isDirectory: true)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        try payload.write(to: raw.appendingPathComponent(spec.fileName))

        let original = ModelRegistry.baseURL
        defer { ModelRegistry.baseURL = original }
        ModelRegistry.baseURL = URL(string: "https://unreachable.invalid/")!
        do {
            _ = try await store.compiledModel(for: spec)
            XCTFail("expected the compile step to reject the fake model")
        } catch ModelStore.ModelError.compileFailed {
            // Verified and handed to the compiler without touching the network.
        }
    }

    /// A full-size file with the wrong contents (stale, from an older model with the same name)
    /// must be thrown away and downloaded again, not reported as an integrity failure.
    func testStaleFullSizeFileIsDownloadedAgain() async throws {
        let root = try makeTempRoot()
        let store = ModelStore(root: root)
        let spec = ModelSpec(name: "t", fileName: "t.mlmodel", sha256: String(repeating: "0", count: 64),
                             sizeBytes: 5, version: "1")
        let raw = root.appendingPathComponent("raw", isDirectory: true)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        let file = raw.appendingPathComponent(spec.fileName)
        try Data("stale".utf8).write(to: file)

        let original = ModelRegistry.baseURL
        defer { ModelRegistry.baseURL = original }
        ModelRegistry.baseURL = URL(string: "https://unreachable.invalid/")!
        do {
            _ = try await store.compiledModel(for: spec)
            XCTFail("expected the download to fail: the host doesn't resolve")
        } catch ModelStore.ModelError.verificationFailed {
            XCTFail("a stale file should trigger a new download, not an integrity error")
        } catch {
            // Reached the network, so the stale file was dropped and a download was attempted.
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testRemoveStaleModelsKeepsOnlyCurrentVersions() async throws {
        let root = try makeTempRoot()
        let store = ModelStore(root: root)
        let fm = FileManager.default
        func makeDir(_ url: URL) throws { try fm.createDirectory(at: url, withIntermediateDirectories: true) }

        let current = await store.compiledURL(for: ModelRegistry.gfpgan)
        let compiled = root.appendingPathComponent("compiled", isDirectory: true)
        let oldGFPGAN = compiled.appendingPathComponent("v1/\(ModelRegistry.gfpgan.name).mlmodelc", isDirectory: true)
        let keptV1 = await store.compiledURL(for: ModelRegistry.realESRGAN)   // still version 1
        let goneVersion = compiled.appendingPathComponent("v0/removed-model.mlmodelc", isDirectory: true)
        for dir in [current, oldGFPGAN, keptV1, goneVersion] { try makeDir(dir) }

        let raw = root.appendingPathComponent("raw", isDirectory: true)
        try makeDir(raw)
        let oldRaw = raw.appendingPathComponent("GFPGAN.mlmodel")
        let partial = raw.appendingPathComponent(ModelRegistry.gfpgan.fileName)   // a resumable download
        try Data("x".utf8).write(to: oldRaw)
        try Data("x".utf8).write(to: partial)

        await store.removeStaleModels()

        XCTAssertTrue(fm.fileExists(atPath: current.path))
        XCTAssertTrue(fm.fileExists(atPath: keptV1.path))
        XCTAssertFalse(fm.fileExists(atPath: oldGFPGAN.path))
        XCTAssertFalse(fm.fileExists(atPath: goneVersion.deletingLastPathComponent().path), "empty version folder")
        XCTAssertFalse(fm.fileExists(atPath: oldRaw.path))
        XCTAssertTrue(fm.fileExists(atPath: partial.path))
    }

    /// The path the face parser ships through: unzip a `.mlpkgz`, compile, load, run.
    /// `AddOne.mlpkgz` zips `AddOne.mlpackage`, a one-op ML Program (`y = x + 1`) built with
    /// coremltools' MIL builder.
    func testCompilesPackageArchive() async throws {
        let archive = try XCTUnwrap(Bundle.module.url(forResource: "AddOne", withExtension: "mlpkgz",
                                                      subdirectory: "Fixtures"))
        let compiled = try await ModelStore.compileModel(at: archive)
        defer { try? FileManager.default.removeItem(at: compiled) }
        let model = try MLModel(contentsOf: compiled)
        let x = try MLMultiArray(shape: [1], dataType: .float32)
        x[0] = 1
        let out = try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["x": x]))
        XCTAssertEqual(out.featureValue(for: "y")?.multiArrayValue?[0].floatValue, 2)
    }

    /// A damaged archive must fail (not hang waiting on ditto) so setup can show the error.
    func testCompileRejectsCorruptPackageArchive() async throws {
        let archive = try makeTempRoot().appendingPathComponent("t.mlpkgz")
        try Data("not a zip".utf8).write(to: archive)
        do {
            _ = try await ModelStore.compileModel(at: archive)
            XCTFail("expected compiling a corrupt archive to throw")
        } catch {}
    }

    /// The archive must hold `<name>.mlpackage`, matching its own file name.
    func testCompileRejectsArchiveWithWrongPackageName() async throws {
        let root = try makeTempRoot()
        let package = root.appendingPathComponent("Other.mlpackage", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: package.appendingPathComponent("Manifest.json"))
        let archive = root.appendingPathComponent("t.mlpkgz")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--keepParent", package.path, archive.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)
        do {
            _ = try await ModelStore.compileModel(at: archive)
            XCTFail("expected an archive without t.mlpackage to throw")
        } catch {}
    }

    func testVerifyFailsAndDeletesOnMismatch() async throws {
        let root = try makeTempRoot()
        let store = ModelStore(root: root)
        let file = root.appendingPathComponent("bad.bin")
        try Data("corrupt".utf8).write(to: file)
        let spec = ModelSpec(name: "t", fileName: "bad.bin", sha256: String(repeating: "0", count: 64),
                             sizeBytes: 7, version: "1")
        do {
            try await store.verify(file, spec: spec)
            XCTFail("expected verification to throw")
        } catch ModelStore.ModelError.verificationFailed {
            // The bad file must be removed so a retry re-downloads cleanly.
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }
}
