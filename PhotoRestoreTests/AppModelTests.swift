import XCTest
import RestoreEngine
@testable import PhotoRestore

@MainActor
final class AppModelTests: XCTestCase {

    private func makeItem(
        id: UUID = UUID(), input: URL = URL(fileURLWithPath: "/tmp/a.png"),
        status: BatchItemStatus = .queued, appliedConfig: RestoreConfig? = nil
    ) -> UIItem {
        UIItem(id: id, input: input, status: status, afterPreview: nil, appliedConfig: appliedConfig)
    }

    private func makeTempDirectory() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    /// Resolve symlinks on both sides of a path comparison -- `expand`'s directory enumerator
    /// returns resolved paths (e.g. /private/var on macOS), which may differ from the
    /// unresolved paths used to construct test fixtures.
    private func resolved(_ urls: [URL]) -> [URL] { urls.map { $0.resolvingSymlinksInPath() } }

    // MARK: - sizeTarget

    func testSizeTargetKeepIsSame() {
        let model = AppModel()
        model.sizeChoice = .keep
        XCTAssertEqual(model.sizeTarget(), .same)
    }

    func testSizeTargetScaleFactors() {
        let model = AppModel()
        model.sizeChoice = .x2
        XCTAssertEqual(model.sizeTarget(), .scale(factor: 2))
        model.sizeChoice = .x3
        XCTAssertEqual(model.sizeTarget(), .scale(factor: 3))
        model.sizeChoice = .x4
        XCTAssertEqual(model.sizeTarget(), .scale(factor: 4))
    }

    func testSizeTargetCustomEmptyIsSame() {
        let model = AppModel()
        model.sizeChoice = .custom
        model.customWidth = ""
        model.customHeight = ""
        XCTAssertEqual(model.sizeTarget(), .same)
    }

    func testSizeTargetCustomWidthOnly() {
        let model = AppModel()
        model.sizeChoice = .custom
        model.customWidth = "1920"
        model.customHeight = ""
        XCTAssertEqual(model.sizeTarget(), .size(width: 1920, height: nil))
    }

    func testSizeTargetCustomBothDimensions() {
        let model = AppModel()
        model.sizeChoice = .custom
        model.customWidth = "1920"
        model.customHeight = "1080"
        XCTAssertEqual(model.sizeTarget(), .size(width: 1920, height: 1080))
    }

    // MARK: - currentConfig / divergences

    func testCurrentConfigMapsSettings() {
        let model = AppModel()
        model.sizeChoice = .x2
        model.faceEnabled = false
        model.restorationIntensity = 0.3
        model.matchColor = false
        model.matchGrain = false
        model.skipLargeFaces = false
        model.autoContrast = false

        let config = model.currentConfig()
        XCTAssertEqual(config.target, .scale(factor: 2))
        XCTAssertFalse(config.doFace)
        XCTAssertEqual(config.faceBlend, 0.3)
        XCTAssertFalse(config.matchFaceColor)
        XCTAssertFalse(config.faceGrain)
        XCTAssertEqual(config.faceRestoreThreshold, 0)
        XCTAssertFalse(config.doContrast)
    }

    func testDivergencesReflectCurrentSettings() {
        let model = AppModel()
        XCTAssertEqual(model.divergences(for: nil), [])

        model.faceEnabled = false
        XCTAssertEqual(model.divergences(for: nil), ["Faces off"])
    }

    // MARK: - canReRestore

    func testCanReRestore() {
        let model = AppModel()
        var item = makeItem(status: .queued)
        XCTAssertFalse(model.canReRestore(item))

        item.status = .done
        item.appliedConfig = model.currentConfig()
        XCTAssertFalse(model.canReRestore(item))

        model.faceEnabled = false
        XCTAssertTrue(model.canReRestore(item))
    }

    /// A done photo can be restored again after a change to how it's saved, not only to how it's
    /// restored: the JPEG quality of a JPEG result, or the format.
    func testDonePhotoCanBeRestoredAgainAfterAnOutputSettingChange() {
        let model = AppModel()
        let input = URL(fileURLWithPath: "/scans/a.jpg")
        var item = makeItem(input: input, status: .done, appliedConfig: model.currentConfig())
        model.items = [item]
        item.output = model.currentPolicy().outputURL(for: input)
        item.appliedJPEGQuality = model.jpegQuality
        XCTAssertFalse(model.canReRestore(item))

        model.jpegQuality = 60
        XCTAssertTrue(model.canReRestore(item))

        model.jpegQuality = item.appliedJPEGQuality!
        model.outputFormat = .png
        XCTAssertTrue(model.canReRestore(item))
    }

    func testFailedPhotosCanBeRetried() {
        XCTAssertTrue(AppModel().canReRestore(makeItem(status: .failed("boom"))))
    }

    /// A skipped photo offers a retry only when it would actually run: retrying one whose
    /// output path holds a file must not replace that file unless overwriting is on.
    func testSkippedPhotosCanBeRetriedOnlyWhenTheyWouldRun() throws {
        let model = AppModel()
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let item = makeItem(input: dir.appendingPathComponent("a.png"), status: .skipped("already restored"))
        model.outputDirectory = out

        XCTAssertTrue(model.canReRestore(item), "nothing at the output path any more")

        try ImageSaving.save(RGBImage(width: 2, height: 2, fill: 1), to: out.appendingPathComponent("a.png"))
        XCTAssertFalse(model.canReRestore(item), "would be skipped again")

        model.overwrite = true
        XCTAssertTrue(model.canReRestore(item))

        model.outputDirectory = dir  // the output would replace the original itself
        XCTAssertFalse(model.canReRestore(item))
    }

    // MARK: - output layout

    func testPhotosFromOneFolderGoToItsRestoredFolder() {
        let model = AppModel()
        let a = URL(fileURLWithPath: "/scans/a.jpg")
        model.items = [makeItem(input: a)]

        XCTAssertEqual(model.currentPolicy().outputURL(for: a).path, "/scans/Restored/a.jpg")
    }

    /// Scanners restart their numbering, so the same name in two subfolders is common.
    func testSameNamedPhotosInSubfoldersGetSeparateOutputs() {
        let model = AppModel()
        let a = URL(fileURLWithPath: "/scans/1950s/scan001.png")
        let b = URL(fileURLWithPath: "/scans/1960s/scan001.png")
        model.items = [makeItem(input: a), makeItem(input: b)]

        let policy = model.currentPolicy()
        XCTAssertEqual(policy.outputDirectory.path, "/scans/Restored")
        XCTAssertEqual(policy.outputURL(for: a).path, "/scans/Restored/1950s/scan001.png")
        XCTAssertEqual(policy.outputURL(for: b).path, "/scans/Restored/1960s/scan001.png")
    }

    /// Adding photos from another folder later doesn't move where the queued ones are saved;
    /// emptying the list lets the next photos pick a new place.
    func testLaterAdditionsKeepTheOutputLayout() {
        let model = AppModel()
        let a = makeItem(input: URL(fileURLWithPath: "/scans/1950s/a.png"))
        let b = makeItem(input: URL(fileURLWithPath: "/scans/1960s/b.png"))

        model.fixLayout(adding: [a.input]); model.items = [a]
        model.fixLayout(adding: [b.input]); model.items.append(b)
        let policy = model.currentPolicy()
        XCTAssertEqual(policy.outputURL(for: a.input).path, "/scans/1950s/Restored/a.png")
        XCTAssertEqual(policy.outputURL(for: b.input).path, "/scans/1950s/Restored/b.png")

        model.remove(a); model.remove(b)
        model.fixLayout(adding: [b.input]); model.items = [b]
        XCTAssertEqual(model.currentPolicy().outputURL(for: b.input).path, "/scans/1960s/Restored/b.png")
    }

    /// Photos sharing only "/Volumes" or "/" don't get an output folder at the disk root.
    func testPhotosOnDifferentDisksGoBesideTheFirstPhoto() {
        let model = AppModel()
        let a = URL(fileURLWithPath: "/Volumes/Scans/1950s/a.tif")
        let b = URL(fileURLWithPath: "/Volumes/Backup/b.jpg")
        model.items = [makeItem(input: a), makeItem(input: b)]

        let policy = model.currentPolicy()
        XCTAssertEqual(policy.outputURL(for: a).path, "/Volumes/Scans/1950s/Restored/a.png")
        XCTAssertEqual(policy.outputURL(for: b).path, "/Volumes/Scans/1950s/Restored/b.jpg")
    }

    func testDisplayNameShowsSubfolderOnlyWhenThereIsOne() {
        let model = AppModel()
        let a = makeItem(input: URL(fileURLWithPath: "/scans/1950s/scan001.png"))
        let b = makeItem(input: URL(fileURLWithPath: "/scans/1960s/scan001.png"))

        model.items = [a]
        XCTAssertEqual(model.displayName(for: a), "scan001.png")

        model.items = [a, b]
        XCTAssertEqual(model.displayName(for: a), "1950s/scan001.png")
        XCTAssertEqual(model.displayName(for: b), "1960s/scan001.png")
    }

    // MARK: - move

    func testMoveReordersItems() {
        let model = AppModel()
        let a = UUID(), b = UUID(), c = UUID()
        model.items = [makeItem(id: a), makeItem(id: b), makeItem(id: c)]

        model.move(id: c, before: a)

        XCTAssertEqual(model.items.map(\.id), [c, a, b])
    }

    func testMoveToEndWhenTargetMissing() {
        let model = AppModel()
        let a = UUID(), b = UUID(), missing = UUID()
        model.items = [makeItem(id: a), makeItem(id: b)]

        model.move(id: a, before: missing)

        XCTAssertEqual(model.items.map(\.id), [b, a])
    }

    /// Dropping on the right half of the last photo moves the dragged one to the end.
    func testMoveAfterTheLastPhoto() {
        let model = AppModel()
        let a = UUID(), b = UUID(), c = UUID()
        model.items = [makeItem(id: a), makeItem(id: b), makeItem(id: c)]

        model.move(id: a, before: model.id(after: c))
        XCTAssertEqual(model.items.map(\.id), [b, c, a])

        model.move(id: a, before: model.id(after: b))
        XCTAssertEqual(model.items.map(\.id), [b, a, c])
    }

    // MARK: - remove

    func testRemoveSelectsTheNeighbor() {
        let model = AppModel()
        let a = UUID(), b = UUID(), c = UUID()
        model.items = [makeItem(id: a), makeItem(id: b), makeItem(id: c)]

        model.selectedID = b
        model.remove(model.items[1])
        XCTAssertEqual(model.selectedID, c)

        model.remove(model.items[1])
        XCTAssertEqual(model.selectedID, a, "removing the last photo selects the one before it")
    }

    func testRemoveIgnoresThePhotoBeingRestored() {
        let model = AppModel()
        let item = makeItem(status: .processing)
        model.items = [item]

        model.remove(item)

        XCTAssertEqual(model.items.map(\.id), [item.id])
    }

    func testSelectAdjacentStepsAndStopsAtTheEnds() {
        let model = AppModel()
        let a = UUID(), b = UUID()
        model.items = [makeItem(id: a), makeItem(id: b)]
        model.selectedID = a

        model.selectAdjacent(1)
        XCTAssertEqual(model.selectedID, b)
        model.selectAdjacent(1)
        XCTAssertEqual(model.selectedID, b)
        model.selectAdjacent(-1)
        XCTAssertEqual(model.selectedID, a)
        model.selectAdjacent(-1)
        XCTAssertEqual(model.selectedID, a)
    }

    // MARK: - expand

    func testExpandFindsImagesSortedAndIgnoresNonImages() throws {
        let model = AppModel()
        let tmp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let imgB = tmp.appendingPathComponent("b.png")
        let imgA = tmp.appendingPathComponent("a.png")
        let txt = tmp.appendingPathComponent("notes.txt")
        try ImageSaving.save(RGBImage(width: 2, height: 2, fill: 1), to: imgB)
        try ImageSaving.save(RGBImage(width: 2, height: 2, fill: 1), to: imgA)
        try "hello".write(to: txt, atomically: true, encoding: .utf8)

        XCTAssertEqual(resolved(model.expand([tmp])), resolved([imgA, imgB]))
    }

    func testExpandRespectsIncludeSubfoldersToggle() throws {
        let model = AppModel()
        let tmp = try makeTempDirectory()
        let sub = tmp.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let top = tmp.appendingPathComponent("top.png")
        let nested = sub.appendingPathComponent("nested.png")
        try ImageSaving.save(RGBImage(width: 2, height: 2, fill: 1), to: top)
        try ImageSaving.save(RGBImage(width: 2, height: 2, fill: 1), to: nested)

        model.includeSubfolders = false
        XCTAssertEqual(resolved(model.expand([tmp])), resolved([top]))

        model.includeSubfolders = true
        XCTAssertEqual(resolved(model.expand([tmp])), resolved([nested, top]))
    }

    func testExpandDedupesAgainstExistingItems() throws {
        let model = AppModel()
        let tmp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let imgA = tmp.appendingPathComponent("a.png")
        let imgB = tmp.appendingPathComponent("b.png")
        try ImageSaving.save(RGBImage(width: 2, height: 2, fill: 1), to: imgA)
        try ImageSaving.save(RGBImage(width: 2, height: 2, fill: 1), to: imgB)

        model.items = [makeItem(input: imgA)]

        XCTAssertEqual(resolved(model.expand([tmp])), resolved([imgB]))
    }

    /// Re-adding a folder that was restored before, or selecting everything in it, leaves its
    /// earlier outputs out.
    func testExpandSkipsOutputFolders() throws {
        let model = AppModel()
        let tmp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let restored = tmp.appendingPathComponent("Restored", isDirectory: true)
        let chosen = tmp.appendingPathComponent("chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: restored, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let original = tmp.appendingPathComponent("a.png")
        let defaultOutput = restored.appendingPathComponent("a.png")
        let chosenOutput = chosen.appendingPathComponent("a.png")
        for url in [original, defaultOutput, chosenOutput] {
            try ImageSaving.save(RGBImage(width: 2, height: 2, fill: 1), to: url)
        }

        XCTAssertEqual(resolved(model.expand([tmp])), resolved([original, chosenOutput]))
        XCTAssertEqual(resolved(model.expand([original, restored])), resolved([original]))

        model.outputDirectory = chosen
        XCTAssertEqual(resolved(model.expand([tmp])), resolved([defaultOutput, original]))
        XCTAssertEqual(resolved(model.expand([chosen])), resolved([chosenOutput]),
                       "a chosen output folder that is dropped itself is restored")
    }

    // MARK: - apply (event stream -> UI state)

    func testApplyItemStartedSetsProcessingAndSelection() {
        let model = AppModel()
        let id = UUID()
        model.items = [makeItem(id: id, status: .queued)]
        model.selectedID = nil

        model.apply(.itemStarted(id: id))

        XCTAssertEqual(model.items[0].status, .processing)
        XCTAssertEqual(model.selectedID, id)
    }

    func testApplyItemFinishedSetsDoneConfigAndOutput() {
        let model = AppModel()
        let id = UUID()
        let input = URL(fileURLWithPath: "/tmp/a.png")
        let output = URL(fileURLWithPath: "/tmp/Restored/a.png")
        model.items = [makeItem(id: id, input: input, status: .processing)]
        let config = RestoreConfig(faceBlend: 0.5)

        model.apply(.itemFinished(id: id, output: output, config: config, jpegQuality: nil))

        XCTAssertEqual(model.items[0].status, .done)
        XCTAssertEqual(model.items[0].appliedConfig, config)
        XCTAssertEqual(model.items[0].output, output)
        XCTAssertNil(model.items[0].appliedJPEGQuality)
    }

    /// A failed or skipped photo keeps no stage preview: the viewer must not show it as a result.
    func testApplyItemFailedAndSkippedDropPreviews() {
        let model = AppModel()
        let id1 = UUID(), id2 = UUID()
        model.items = [
            makeItem(id: id1, status: .processing),
            makeItem(id: id2, status: .processing),
        ]
        model.items[0].afterPreview = NSImage(size: NSSize(width: 1, height: 1))
        model.items[1].afterPreview = NSImage(size: NSSize(width: 1, height: 1))

        model.apply(.itemFailed(id: id1, reason: "boom"))
        model.apply(.itemSkipped(id: id2, reason: "cancelled"))

        XCTAssertEqual(model.items[0].status, .failed("boom"))
        XCTAssertEqual(model.items[1].status, .skipped("cancelled"))
        XCTAssertNil(model.items[0].afterPreview)
        XCTAssertNil(model.items[1].afterPreview)
    }

    func testApplyBatchProgressAndFinished() {
        let model = AppModel()
        model.isRunning = true

        model.apply(.batchProgress(completed: 2, total: 5))
        XCTAssertEqual(model.completed, 2)
        XCTAssertEqual(model.total, 5)

        model.apply(.batchFinished)
        XCTAssertFalse(model.isRunning)
    }

    func testDockBadgeCountsPhotosLeftWhileRunning() {
        let model = AppModel()
        defer { NSApp.dockTile.badgeLabel = nil }
        model.isRunning = true

        model.apply(.batchProgress(completed: 2, total: 5))
        XCTAssertEqual(NSApp.dockTile.badgeLabel, "3")

        model.pause()
        XCTAssertNil(NSApp.dockTile.badgeLabel)
    }
}
