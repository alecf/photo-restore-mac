import SwiftUI
import RestoreEngine
import UniformTypeIdentifiers

/// Horizontal tray of every queued image with a status badge — peruse a 100+ batch while the
/// viewer shows one before/after at a time. Click to select (then ← → to step through and
/// Delete to remove), drag to reorder, hover to remove, re-restore a done photo with the
/// current settings, and right-click for the same actions plus Show in Finder.
struct FilmstripView: View {
    @ObservedObject var model: AppModel
    @FocusState private var focused: Bool
    @State private var isDropTargeted = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: true) {
                LazyHStack(spacing: 10) {
                    ForEach(model.items) { item in
                        FilmstripCell(model: model, item: item) { focused = true }
                            .id(item.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .dropDestination(for: URL.self) { urls, _ in
                model.add(urls: urls)
                return !urls.isEmpty
            } isTargeted: { isDropTargeted = $0 }
            .overlay { if isDropTargeted { DropOutline().padding(4) } }
            .onChange(of: model.selectedID) { _, id in
                if let id { withAnimation { proxy.scrollTo(id) } }
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .left: model.selectAdjacent(-1)
            case .right: model.selectAdjacent(1)
            default: break
            }
        }
        .onDeleteCommand { if let item = model.selectedItem { model.remove(item) } }
    }
}

/// A filmstrip photo being dragged to a new position. Its own type rather than a string: a
/// cell that accepted strings also swallowed photos dragged in from Finder, so they were never
/// added.
private struct FilmstripPhotoDrag: Codable, Transferable {
    let id: UUID
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .filmstripPhoto)
    }
}

private extension UTType {
    static let filmstripPhoto = UTType(exportedAs: "com.alecf.PhotoRestore.filmstrip-photo")
}

private struct FilmstripCell: View {
    @ObservedObject var model: AppModel
    let item: UIItem
    /// Called when the cell is clicked, so the filmstrip takes keyboard focus.
    let onSelect: () -> Void
    @State private var hovering = false

    private var selected: Bool { item.id == model.selectedID }
    private var isDone: Bool { if case .done = item.status { return true }; return false }
    private var isProcessing: Bool { item.status == .processing }

    var body: some View {
        VStack(spacing: 4) {
            thumb
                .overlay(alignment: .topLeading) { if hovering && !isProcessing { removeButton } }
                .overlay(alignment: .bottomLeading) { if isDone || model.canReRestore(item) { redoButton } }
                .overlay(alignment: .bottomTrailing) { statusBadge }
            Text(item.input.lastPathComponent)
                .font(.caption2).lineLimit(1).truncationMode(.middle)
                .frame(width: 84)
                .foregroundStyle(selected ? .primary : .secondary)
        }
        .onHover { hovering = $0 }
        .onTapGesture { model.selectedID = item.id; onSelect() }
        .draggable(FilmstripPhotoDrag(id: item.id)) { dragPreview }
        .dropDestination(for: FilmstripPhotoDrag.self) { drags, location in
            guard let drag = drags.first else { return false }
            // The right half of a photo means "after it", so a photo can be moved to the end.
            let before = location.x < 42 ? item.id : model.id(after: item.id)
            model.move(id: drag.id, before: before)
            return true
        }
        .contextMenu { actions }
        // One element per photo for VoiceOver; the hover buttons are reachable as its actions.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.input.lastPathComponent), \(item.status.label)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.selectedID = item.id; onSelect() }
        .accessibilityActions { actions }
    }

    @ViewBuilder private var actions: some View {
        if let output = item.output {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
        }
        Button("Show Original in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.input]) }
        if model.canReRestore(item) {
            Divider()
            Button("Restore Again") { model.reRestore(item) }
        }
        if !isProcessing {
            Divider()
            Button("Remove from List") { model.remove(item) }
        }
    }

    private var thumb: some View {
        Group {
            if let t = model.thumbnail(for: item) {
                Image(nsImage: t).resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.15)
            }
        }
        .frame(width: 84, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 3))
    }

    private var dragPreview: some View {
        (model.thumbnail(for: item).map { Image(nsImage: $0).resizable() } ?? Image(systemName: "photo").resizable())
            .scaledToFill().frame(width: 60, height: 60).clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var statusBadge: some View {
        Image(systemName: item.status.symbol)
            .font(.caption2.weight(.bold))
            .symbolEffect(.pulse, isActive: { if case .processing = item.status { return true }; return false }())
            .padding(3).background(.ultraThinMaterial, in: Circle())
            .foregroundStyle(item.status.tint)
            .padding(4)
            .help(item.status.label)
    }

    /// Re-restore with the current settings. Disabled when those settings match the ones that
    /// produced this result (the output would be identical).
    private var redoButton: some View {
        let enabled = model.canReRestore(item)
        return Button { model.reRestore(item) } label: {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.body)
                .padding(3)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Color.accentColor : Color.secondary.opacity(0.5))
        .disabled(!enabled)
        .padding(4)
        .help(enabled ? "Restore again with the current settings"
                      : "Already restored with the current settings")
    }

    private var removeButton: some View {
        Button { model.remove(item) } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.body)
                .padding(3).background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(4)
        .help("Remove from the list")
    }
}
