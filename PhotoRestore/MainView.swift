import SwiftUI
import RestoreEngine

/// The working layout once photos are queued: toolbar, before/after viewer for the selected
/// image, a filmstrip of all queued images, and an always-available settings inspector (the
/// modern macOS "drawer") that applies to whatever restores next.
struct MainView: View {
    @ObservedObject var model: AppModel
    /// Photos are being dragged over the window, so the viewer shows where they'll go.
    var isDropTargeted = false
    @State private var showSettings = true
    @State private var comparePosition: CGFloat = 0.5

    private var selected: UIItem? { model.selectedItem }

    private var hasQueued: Bool {
        model.items.contains { if case .queued = $0.status { return true }; return false }
    }

    var body: some View {
        VStack(spacing: 0) {
            viewer
                .overlay { if isDropTargeted { DropOutline().padding(8) } }
            Divider()
            FilmstripView(model: model)
                .frame(height: 132)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { model.chooseOutputDirectory() } label: {
                    Label(model.effectiveOutputDirectory.lastPathComponent, systemImage: "folder")
                        .labelStyle(.titleAndIcon)
                }
                .help("Saving to \((model.effectiveOutputDirectory.path as NSString).abbreviatingWithTildeInPath). Click to choose another folder.")
            }
            ToolbarItem(placement: .principal) {
                if model.total > 0 {
                    HStack(spacing: 8) {
                        ProgressView(value: Double(model.completed), total: Double(max(model.total, 1)))
                            .frame(width: 120)
                        Text("\(model.completed) / \(model.total)")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.choosePhotos() } label: {
                    Label("Add Photos", systemImage: "plus")
                }
                .keyboardShortcut("o")
                .help("Add photos or folders")

                Button { model.isRunning ? model.pause() : model.start() } label: {
                    Label(model.isRunning ? "Pause" : "Start",
                          systemImage: model.isRunning ? "pause.fill" : "play.fill")
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!hasQueued && !model.isRunning)

                Button { showSettings.toggle() } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                    .help("Settings")
            }
        }
        .inspector(isPresented: $showSettings) {
            SettingsView(model: model)
                .inspectorColumnWidth(min: 280, ideal: 320, max: 380)
        }
        .navigationTitle("Photo Restore")
        .navigationSubtitle(selected?.input.lastPathComponent ?? "")
    }

    @ViewBuilder private var viewer: some View {
        if let item = selected {
            BeforeAfterView(
                before: model.beforeImage(for: item),
                after: item.afterPreview,
                status: item.status,
                divergences: model.divergences(for: item.appliedConfig),
                fraction: $comparePosition
            )
            .id(item.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .underPageBackgroundColor))
        } else {
            Color(nsColor: .underPageBackgroundColor)
        }
    }
}
