import SwiftUI
import AppKit
import RestoreEngine
import UniformTypeIdentifiers

/// Display state for one queued image, mirrored from the engine's `BatchItem` for SwiftUI.
struct UIItem: Identifiable {
    let id: UUID
    let input: URL
    var status: BatchItemStatus
    var afterPreview: NSImage?         // latest stage preview / final result (downsampled)
    var appliedConfig: RestoreConfig?  // the settings this result was produced with (nil until done)
    var output: URL?                   // where the result was written (nil until done)
    var appliedJPEGQuality: Int?       // the JPEG quality it was saved at (nil for PNG or until done)
}

/// The app's single source of truth. Owns the model store, inference engine, and batch
/// coordinator; consumes the engine's event stream on the main actor and projects it into
/// observable view state. Settings are *live* — pushed to the coordinator on every change, so
/// they apply to whatever is restored next (including re-restores).
@MainActor
final class AppModel: ObservableObject {
    // Setup / readiness
    @Published var modelsReady = false
    @Published var setupMessage: String?
    @Published var isPreparing = false
    @Published var downloadProgress: Double?   // 0...1 while downloading models

    // Queue + selection
    @Published var items: [UIItem] = []
    @Published var selectedID: UUID?
    @Published var isRunning = false { didSet { updateDockBadge() } }
    @Published var completed = 0 { didSet { updateDockBadge() } }
    @Published var total = 0 { didSet { updateDockBadge() } }

    // Settings (mapped to RestoreConfig + OutputPolicy). Changing any pushes to the coordinator.
    @Published var sizeChoice: SizeChoice = .keep { didSet { applyCurrentSettings() } }
    @Published var customWidth = "" { didSet { applyCurrentSettings() } }
    @Published var customHeight = "" { didSet { applyCurrentSettings() } }
    @Published var faceEnabled = true { didSet { applyCurrentSettings() } }
    @Published var restorationIntensity = 0.8 { didSet { applyCurrentSettings() } }
    @Published var matchColor = true { didSet { applyCurrentSettings() } }
    @Published var matchGrain = true { didSet { applyCurrentSettings() } }
    @Published var skipLargeFaces = true { didSet { applyCurrentSettings() } }
    @Published var autoContrast = true { didSet { applyCurrentSettings() } }
    @Published var outputFormat: OutputFormat = .keep { didSet { applyCurrentSettings() } }
    @Published var jpegQuality = 95 { didSet { applyCurrentSettings() } }
    @Published var overwrite = false { didSet { applyCurrentSettings() } }
    @Published var includeSubfolders = true
    @Published var outputDirectory: URL? { didSet { applyCurrentSettings() } }

    private let store = ModelStore()
    private var engine: InferenceEngine?
    private var coordinator: BatchCoordinator?
    private var eventTask: Task<Void, Never>?
    private let thumbnails = ThumbnailCache()

    enum SizeChoice: String, CaseIterable, Identifiable {
        case keep = "Keep original", x2 = "2×", x3 = "3×", x4 = "4×", custom = "Custom"
        var id: String { rawValue }
    }

    init() { Task { await refreshReadiness() } }

    // MARK: - Readiness / setup

    func refreshReadiness() async {
        modelsReady = await store.isReady()
        if modelsReady {
            await store.removeStaleModels()   // e.g. the previous version after a model update
            await buildEngineIfNeeded()
        }
    }

    /// Total model download size for display, e.g. "295.8 MB".
    var modelDownloadSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(ModelRegistry.totalBytes), countStyle: .file)
    }

    func downloadModels() async {
        isPreparing = true; setupMessage = "Downloading models…"; downloadProgress = 0
        defer { isPreparing = false; downloadProgress = nil }
        do {
            try await store.ensureAll { fraction in
                // These hops can land out of order or after the download ends: only ever move
                // forward, and leave a finished download's cleared progress alone.
                Task { @MainActor [weak self] in
                    guard let self, let current = self.downloadProgress, fraction > current else { return }
                    self.downloadProgress = fraction
                }
            }
            setupMessage = nil
            await refreshReadiness()
        } catch { setupMessage = error.localizedDescription }
    }

    func importModels(from directory: URL) async {
        isPreparing = true; setupMessage = "Installing models…"; downloadProgress = nil
        defer { isPreparing = false }
        do {
            let ready = try await store.importLocalModels(from: directory)
            if Set(ready).isSuperset(of: ModelRegistry.all.map(\.name)) {
                setupMessage = nil; await refreshReadiness()
            } else {
                setupMessage = "Folder is missing some model files (need \(ModelRegistry.fileNamesList))."
            }
        } catch { setupMessage = "Couldn't install models: \(error.localizedDescription)" }
    }

    private func buildEngineIfNeeded() async {
        guard engine == nil else { return }
        let urls = await store.compiledURLs()
        do {
            let engine = try InferenceEngine.make(esrganURL: urls.esrgan, gfpganURL: urls.gfpgan, parseURL: urls.parse)
            self.engine = engine
            let coordinator = BatchCoordinator(engine: engine)
            self.coordinator = coordinator
            subscribe(to: coordinator)
            applyCurrentSettings()
            Task { await engine.warmUp() }
        } catch {
            setupMessage = "Couldn't load models: \(error.localizedDescription)"; modelsReady = false
        }
    }

    // MARK: - Settings

    func currentConfig() -> RestoreConfig {
        RestoreConfig(
            target: sizeTarget(), strength: .conservative,
            doFace: faceEnabled, doContrast: autoContrast,
            faceBlend: restorationIntensity,
            faceRestoreThreshold: skipLargeFaces ? 500 : 0,
            faceGrain: matchGrain, matchFaceColor: matchColor, device: .auto
        )
    }

    func sizeTarget() -> Resolution.Target {
        switch sizeChoice {
        case .keep: return .same
        case .x2: return .scale(factor: 2)
        case .x3: return .scale(factor: 3)
        case .x4: return .scale(factor: 4)
        case .custom:
            let w = Int(customWidth), h = Int(customHeight)
            return (w == nil && h == nil) ? .same : .size(width: w, height: h)
        }
    }

    /// Output settings for the queued photos. Photos keep their folder layout under the output
    /// folder, relative to the deepest folder holding the first photos added, so two photos with
    /// the same name in different subfolders get separate outputs. By default the output folder
    /// is "Restored" inside that common folder.
    func currentPolicy() -> OutputPolicy {
        let layout = layout ?? Self.layout(for: items.map(\.input))
        return OutputPolicy(outputDirectory: outputDirectory ?? defaultOutputDirectory(in: layout.base),
                            format: outputFormat, jpegQuality: jpegQuality, overwrite: overwrite,
                            sourceRoot: layout.root)
    }

    /// The folder outputs mirror (`root`) and the one the default output folder goes in
    /// (`base`). Fixed by the first photos added, so adding more never moves where queued
    /// photos are saved; reset when the list empties.
    private var layout: (root: URL?, base: URL?)?

    /// Fixes the output layout from `images` if the list doesn't have one yet.
    func fixLayout(adding images: [URL]) {
        if layout == nil { layout = Self.layout(for: items.map(\.input) + images) }
    }

    /// Photos with only "/", "/Users" or "/Volumes" in common (say, on two different disks)
    /// have no folder of their own to write next to, so they go flat into "Restored" beside the
    /// first photo.
    static func layout(for inputs: [URL]) -> (root: URL?, base: URL?) {
        let root = commonFolder(of: inputs).flatMap { ["/", "/Users", "/Volumes"].contains($0.path) ? nil : $0 }
        return (root, root ?? inputs.first?.deletingLastPathComponent())
    }

    /// Where the next restored photo will be saved: the chosen folder, or the default.
    var effectiveOutputDirectory: URL { currentPolicy().outputDirectory }

    private func defaultOutputDirectory(in base: URL?) -> URL {
        let base = base
            ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent(Self.defaultOutputFolderName, isDirectory: true)
    }

    /// The deepest folder that contains every one of `files`, or nil for none.
    static func commonFolder(of files: [URL]) -> URL? {
        let folders = files.map { $0.deletingLastPathComponent().standardizedFileURL.pathComponents }
        guard var common = folders.first else { return nil }
        for folder in folders.dropFirst() {
            common = zip(common, folder).prefix { $0 == $1 }.map(\.0)
        }
        return URL(fileURLWithPath: NSString.path(withComponents: common), isDirectory: true)
    }

    /// The photo's path within the folder its output layout mirrors, e.g. "1950s/scan001.png"
    /// for a batch with subfolders; just the file name otherwise.
    func displayName(for item: UIItem) -> String {
        let parts = item.input.standardizedFileURL.pathComponents
        guard let root = currentPolicy().sourceRoot?.pathComponents,
              parts.count > root.count, Array(parts.prefix(root.count)) == root else {
            return item.input.lastPathComponent
        }
        return parts.dropFirst(root.count).joined(separator: "/")
    }

    static let defaultOutputFolderName = "Restored"

    /// Push current settings to the coordinator so they apply to whatever restores next.
    func applyCurrentSettings() {
        guard let coordinator else { return }
        let config = currentConfig(), policy = currentPolicy()
        Task { await coordinator.updateSettings(config: config, policy: policy) }
    }

    /// Settings that differ from defaults, for the active item / current settings.
    func divergences(for config: RestoreConfig?) -> [String] {
        (config ?? currentConfig()).divergences()
    }

    /// True if restoring the item again could change something: a failed photo can be retried, a
    /// skipped one once it would no longer be skipped (its output is gone, or overwriting is on,
    /// and it wouldn't land on the original), and a done one when anything that shapes its output
    /// file differs now: the restore settings, where or in which format it's saved, or the JPEG
    /// quality of a JPEG result.
    func canReRestore(_ item: UIItem) -> Bool {
        switch item.status {
        case .queued, .processing: return false
        case .failed: return true
        case .skipped:
            let policy = currentPolicy()
            return !policy.isInPlace(for: item.input) && !policy.shouldSkip(for: item.input)
        case .done:
            guard let used = item.appliedConfig else { return false }
            if used != currentConfig() { return true }
            guard let output = item.output else { return false }
            if currentPolicy().outputURL(for: item.input) != output { return true }
            return item.appliedJPEGQuality.map { $0 != jpegQuality } ?? false
        }
    }

    // MARK: - Queue actions

    func add(urls: [URL]) {
        let images = expand(urls)
        guard !images.isEmpty, let coordinator else { return }
        // Check for earlier outputs where these photos will be written, which depends on them.
        fixLayout(adding: images)
        let config = currentConfig(), policy = currentPolicy()
        Task {
            await coordinator.updateSettings(config: config, policy: policy)
            let added = await coordinator.enqueue(images)
            await MainActor.run {
                for item in added where !self.items.contains(where: { $0.id == item.id }) {
                    self.items.append(UIItem(id: item.id, input: item.input, status: item.status))
                }
                if self.selectedID == nil { self.selectedID = self.items.first?.id }
            }
        }
    }

    func start() {
        guard let coordinator else { return }
        isRunning = true
        applyCurrentSettings()
        Task { await coordinator.start() }
    }

    func pause() {
        isRunning = false
        Task { await coordinator?.pause() }
    }

    func reRestore(_ item: UIItem) {
        guard let coordinator, canReRestore(item) else { return }
        if let i = items.firstIndex(where: { $0.id == item.id }) {
            items[i].status = .queued
            items[i].afterPreview = nil
        }
        isRunning = true
        applyCurrentSettings()
        Task { await coordinator.reRestore(id: item.id); await coordinator.start() }
    }

    /// Removes a photo from the list; the one being restored can't be removed. Selection moves to
    /// the photo that took the removed one's place.
    func remove(_ item: UIItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }),
              items[i].status != .processing else { return }
        items.remove(at: i)
        if items.isEmpty { layout = nil }
        if selectedID == item.id { selectedID = items.indices.contains(i) ? items[i].id : items.last?.id }
        Task { await coordinator?.remove(id: item.id) }
    }

    /// Moves a photo in front of `targetID`, or to the end when `targetID` is nil or gone.
    func move(id: UUID, before targetID: UUID?) {
        guard id != targetID,
              let from = items.firstIndex(where: { $0.id == id }) else { return }
        let moved = items.remove(at: from)
        let insertAt = items.firstIndex(where: { $0.id == targetID }) ?? items.count
        items.insert(moved, at: insertAt)
        let order = items.map(\.id)
        Task { await coordinator?.reorder(order) }
    }

    /// The photo after `id` in the list, or nil for the last one.
    func id(after id: UUID) -> UUID? {
        guard let i = items.firstIndex(where: { $0.id == id }), i + 1 < items.count else { return nil }
        return items[i + 1].id
    }

    func choosePhotos() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .folder]
        if panel.runModal() == .OK { add(urls: panel.urls) }
    }

    func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = "Choose Output Folder"
        if panel.runModal() == .OK { outputDirectory = panel.url }
    }

    func beforeImage(for item: UIItem) -> NSImage? { thumbnails.full(item.input) }
    func thumbnail(for item: UIItem) -> NSImage? { thumbnails.thumb(item.input) }

    var selectedItem: UIItem? { items.first { $0.id == selectedID } ?? items.first }

    /// Moves the selection `offset` photos along the filmstrip, stopping at either end.
    func selectAdjacent(_ offset: Int) {
        guard let current = selectedItem, let i = items.firstIndex(where: { $0.id == current.id }) else { return }
        selectedID = items[min(max(i + offset, 0), items.count - 1)].id
    }

    // MARK: - Event stream

    private func subscribe(to coordinator: BatchCoordinator) {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            for await event in coordinator.events { await self?.apply(event) }
        }
    }

    func apply(_ event: BatchEvent) {
        switch event {
        case .itemStarted(let id):
            update(id) { $0.status = .processing }
            if selectedID == nil { selectedID = id }
        case .itemPreview(let id, _, let image):
            let ns = image.nsImage(maxDimension: 1200)
            update(id) { $0.afterPreview = ns }
        case .itemFinished(let id, let output, let config, let quality):
            update(id) {
                $0.status = .done; $0.appliedConfig = config; $0.output = output; $0.appliedJPEGQuality = quality
            }
        // Nothing was saved for a failed or skipped photo, so drop any stage preview rather than
        // show it as if it were the result.
        case .itemFailed(let id, let reason):
            update(id) { $0.status = .failed(reason); $0.afterPreview = nil }
        case .itemSkipped(let id, let reason):
            update(id) { $0.status = .skipped(reason); $0.afterPreview = nil }
        case .batchProgress(let c, let t):
            completed = c; total = t
        case .batchFinished:
            isRunning = false
        }
    }

    private func update(_ id: UUID, _ change: (inout UIItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }

    /// While a batch runs, the Dock icon shows how many photos are left, so progress is
    /// visible from other apps.
    private func updateDockBadge() {
        let remaining = total - completed
        NSApp?.dockTile.badgeLabel = isRunning && remaining > 0 ? "\(remaining)" : nil
    }

    // MARK: - Folder expansion

    func expand(_ urls: [URL]) -> [URL] {
        var found: [URL] = []
        // A chosen output folder picked on purpose may hold the originals too (TIFF scans saved
        // as PNGs beside them), so only a default "Restored" folder is left out at the top level.
        for url in urls where !(outputDirectory == nil && isOutputFolder(url)) {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                let opts: FileManager.DirectoryEnumerationOptions = includeSubfolders
                    ? [.skipsHiddenFiles] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
                if let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: opts) {
                    for case let f as URL in en {
                        if isOutputFolder(f) { en.skipDescendants() }
                        else if ImageLoading.canDecode(url: f) { found.append(f) }
                    }
                }
            } else if ImageLoading.canDecode(url: url) {
                found.append(url)
            }
        }
        let existing = Set(items.map(\.input.standardizedFileURL))
        return found.sorted { $0.path < $1.path }.filter { !existing.contains($0.standardizedFileURL) }
    }

    /// A folder this app writes restored photos into: re-adding a folder that was restored
    /// before must not queue its own outputs as new inputs.
    private func isOutputFolder(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
        if let outputDirectory {
            return url.resolvingSymlinksInPath().path == outputDirectory.resolvingSymlinksInPath().path
        }
        return url.lastPathComponent == Self.defaultOutputFolderName
    }
}
