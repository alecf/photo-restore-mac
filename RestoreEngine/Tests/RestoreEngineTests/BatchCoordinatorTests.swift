import XCTest
@testable import RestoreEngine

/// Identity restorer — returns the input image, emits a preview. No models needed.
private struct FakeRestorer: ImageRestoring {
    func restore(_ loaded: LoadedImage, config: RestoreConfig,
                 onEvent: (@Sendable (RestorePipeline.Event) -> Void)?) async throws -> RGBImage {
        onEvent?(.stageStarted(.contrast))
        onEvent?(.preview(.contrast, loaded.image))
        return loaded.image
    }
}

/// Like `FakeRestorer`, but takes long enough to act while a photo is in flight.
private struct SlowRestorer: ImageRestoring {
    func restore(_ loaded: LoadedImage, config: RestoreConfig,
                 onEvent: (@Sendable (RestorePipeline.Event) -> Void)?) async throws -> RGBImage {
        try await Task.sleep(for: .milliseconds(200))
        return loaded.image
    }
}

final class BatchCoordinatorTests: XCTestCase {

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID())")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func writePNG(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try ImageSaving.save(RGBImage(width: 24, height: 24, fill: 140), to: url)
        return url
    }

    private func makeCoordinator(outputDir: URL, format: OutputFormat = .png, overwrite: Bool = false) async -> BatchCoordinator {
        let c = BatchCoordinator(engine: FakeRestorer())
        await c.updateSettings(config: RestoreConfig(doFace: false),
                               policy: OutputPolicy(outputDirectory: outputDir, format: format, overwrite: overwrite))
        return c
    }

    private func drain(_ coord: BatchCoordinator) async -> [BatchEvent] {
        var events: [BatchEvent] = []
        for await e in coord.events {
            events.append(e)
            if case .batchFinished = e { break }
            if events.count > 10_000 { break }
        }
        return events
    }

    func testProcessesAllItems() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let b = try writePNG("b.png", in: inDir)
        let coord = await makeCoordinator(outputDir: outDir)
        await coord.enqueue([a, b])
        await coord.start()
        _ = await drain(coord)

        let items = await coord.allItems
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.status == .done })
        XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("a.png").path))
    }

    func testFinishedReportsConfigUsed() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let coord = await makeCoordinator(outputDir: outDir)
        await coord.enqueue([a])
        await coord.start()
        let events = await drain(coord)
        let finished = events.compactMap { e -> RestoreConfig? in
            if case .itemFinished(_, _, let cfg, _) = e { return cfg }; return nil
        }
        XCTAssertEqual(finished.first?.doFace, false, "reported config should match live settings")
    }

    func testOneBadImageDoesNotStopTheBatch() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let good = try writePNG("good.png", in: inDir)
        let bad = inDir.appendingPathComponent("bad.png")
        try Data("not an image".utf8).write(to: bad)
        let good2 = try writePNG("good2.png", in: inDir)

        let coord = await makeCoordinator(outputDir: outDir)
        await coord.enqueue([good, bad, good2])
        await coord.start()
        _ = await drain(coord)

        let items = await coord.allItems
        XCTAssertEqual(items.filter { $0.status == .done }.count, 2)
        XCTAssertTrue(items.contains { if case .failed = $0.status { return $0.input.lastPathComponent == "bad.png" }; return false })
    }

    /// An unwritable output folder fails each photo up front with a reason a person can read,
    /// instead of after restoring it, with a file-system error dump.
    func testUnwritableOutputFailsBeforeRestoring() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outDir.path) }
        let readOnly = outDir.appendingPathComponent("Restored")

        let coord = await makeCoordinator(outputDir: readOnly)
        await coord.enqueue([a])
        await coord.start()
        let reasons = await drain(coord).compactMap { e -> String? in
            if case .itemFailed(_, let reason) = e { return reason }; return nil
        }
        XCTAssertEqual(reasons, [OutputError.notWritable(readOnly).description])
    }

    func testInPlaceItemIsSkipped() async throws {
        let dir = try tempDir()
        let a = try writePNG("a.png", in: dir)
        let coord = await makeCoordinator(outputDir: dir, format: .keep)  // output == input dir, same ext
        await coord.enqueue([a])
        await coord.start()
        _ = await drain(coord)
        if case .skipped = (await coord.allItems)[0].status {} else { XCTFail("expected skipped") }
    }

    /// Re-restoring replaces the item's own output even with "overwrite existing" off.
    func testReRestoreRequeuesAndReplacesOutput() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let coord = await makeCoordinator(outputDir: outDir)
        await coord.enqueue([a])
        await coord.start()
        _ = await drain(coord)
        let id = (await coord.allItems)[0].id

        await coord.reRestore(id: id)
        let requeued = await coord.allItems
        XCTAssertEqual(requeued[0].status, .queued)
        await coord.start()
        _ = await drain(coord)
        let done = await coord.allItems
        XCTAssertEqual(done[0].status, .done)
    }

    /// A photo skipped because a file already sits at its output path didn't write that file
    /// (it may be another photo's result or an original), so retrying it leaves the file alone.
    func testReRestoreOfSkippedPhotoKeepsTheExistingFile() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let existing = outDir.appendingPathComponent("a.png")
        try Data("someone else's file".utf8).write(to: existing)
        let coord = await makeCoordinator(outputDir: outDir)
        let id = (await coord.enqueue([a]))[0].id

        await coord.reRestore(id: id)
        await coord.start()
        _ = await drain(coord)

        let items = await coord.allItems
        XCTAssertEqual(items[0].status, .skipped("already restored"))
        XCTAssertEqual(try Data(contentsOf: existing), Data("someone else's file".utf8))
    }

    /// Restoring a photo again after changing its output format targets a different path. A file
    /// already there isn't the photo's own result, so it is left alone.
    func testReRestoreToANewPathKeepsAFileAlreadyThere() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let coord = await makeCoordinator(outputDir: outDir, format: .png)
        let id = (await coord.enqueue([a]))[0].id
        await coord.start()
        _ = await drain(coord)

        let sentinel = outDir.appendingPathComponent("a.jpg")
        try Data("someone else's file".utf8).write(to: sentinel)
        await coord.updateSettings(config: RestoreConfig(doFace: false),
                                   policy: OutputPolicy(outputDirectory: outDir, format: .jpeg))
        await coord.reRestore(id: id)
        await coord.start()
        _ = await drain(coord)

        let items = await coord.allItems
        XCTAssertEqual(items[0].status, .skipped("already restored"))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("someone else's file".utf8))
    }

    /// A photo's own earlier result that something else has rewritten since (another photo with
    /// overwriting on, or the user retouching it) is no longer the photo's to replace.
    func testReRestoreKeepsAnOutputChangedSinceItWasWritten() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let coord = await makeCoordinator(outputDir: outDir)
        let id = (await coord.enqueue([a]))[0].id
        await coord.start()
        _ = await drain(coord)

        let output = outDir.appendingPathComponent("a.png")
        try Data("retouched".utf8).write(to: output)
        await coord.reRestore(id: id)
        await coord.start()
        _ = await drain(coord)

        let items = await coord.allItems
        XCTAssertEqual(items[0].status, .skipped("its output was changed since it was restored"))
        XCTAssertEqual(try Data(contentsOf: output), Data("retouched".utf8))
    }

    /// A Restore Again that fails doesn't use up the photo's claim on its own earlier result:
    /// retrying it once the problem is fixed replaces that result.
    func testRetryAfterAFailedReRestoreReplacesTheOwnOutput() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let coord = await makeCoordinator(outputDir: outDir)
        let id = (await coord.enqueue([a]))[0].id
        await coord.start()
        _ = await drain(coord)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outDir.path) }
        await coord.reRestore(id: id)
        await coord.start()
        _ = await drain(coord)
        if case .failed = (await coord.allItems)[0].status {} else { XCTFail("expected the re-restore to fail") }

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outDir.path)
        await coord.reRestore(id: id)
        await coord.start()
        _ = await drain(coord)
        let items = await coord.allItems
        XCTAssertEqual(items[0].status, .done)
    }

    /// Pause, then Start again before the current photo finishes: the batch keeps going.
    func testStartBeforePauseTakesEffectResumes() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let b = try writePNG("b.png", in: inDir)
        let coord = BatchCoordinator(engine: SlowRestorer())
        await coord.updateSettings(config: RestoreConfig(doFace: false),
                                   policy: OutputPolicy(outputDirectory: outDir, format: .png))
        await coord.enqueue([a, b])
        await coord.start()
        for await e in coord.events { if case .itemStarted = e { break } }
        await coord.pause()
        await coord.start()

        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await e in coord.events { if case .batchFinished = e { return true } }
                return false
            }
            group.addTask { try? await Task.sleep(for: .seconds(5)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(finished, "the batch stalled after the first photo")
        let items = await coord.allItems
        XCTAssertTrue(items.allSatisfy { $0.status == .done })
    }

    /// JPEG quality comes from the live settings, so changing it applies to the next restore.
    func testJPEGQualityFollowsLiveSettings() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        // Detail for the encoder to throw away: a flat image compresses the same at any quality.
        let noise = RGBImage(width: 64, height: 64, pixels: (0..<64 * 64 * 3).map { _ in UInt8.random(in: 0...255) })
        let a = inDir.appendingPathComponent("a.png")
        try ImageSaving.save(noise, to: a)
        let coord = BatchCoordinator(engine: FakeRestorer())
        func setQuality(_ q: Int) async {
            await coord.updateSettings(config: RestoreConfig(doFace: false),
                                       policy: OutputPolicy(outputDirectory: outDir, format: .jpeg, jpegQuality: q))
        }
        func outputSize() throws -> Int {
            let attrs = try FileManager.default.attributesOfItem(atPath: outDir.appendingPathComponent("a.jpg").path)
            return (attrs[.size] as? Int) ?? 0
        }

        await setQuality(5)
        let id = (await coord.enqueue([a]))[0].id
        await coord.start()
        _ = await drain(coord)
        let low = try outputSize()

        await setQuality(100)
        await coord.reRestore(id: id)
        await coord.start()
        _ = await drain(coord)
        XCTAssertGreaterThan(try outputSize(), low)
    }

    func testRemoveAndReorder() async throws {
        let inDir = try tempDir(), outDir = try tempDir()
        let a = try writePNG("a.png", in: inDir)
        let b = try writePNG("b.png", in: inDir)
        let c = try writePNG("c.png", in: inDir)
        let coord = await makeCoordinator(outputDir: outDir)
        let added = await coord.enqueue([a, b, c])
        let ids = added.map(\.id)

        await coord.remove(id: ids[1])  // remove b
        let afterRemove = await coord.allItems
        XCTAssertEqual(afterRemove.map(\.id), [ids[0], ids[2]])

        await coord.reorder([ids[2], ids[0]])
        let afterReorder = await coord.allItems
        XCTAssertEqual(afterReorder.map(\.id), [ids[2], ids[0]])
    }
}
