import SwiftUI
import RestoreEngine

/// Mac-native settings inspector — not a CLI-flag dump. Size + a single restoration-intensity
/// slider up top; everything else under Advanced. Always visible; changes apply live to whatever
/// restores next (and enable per-photo "redo" when they diverge from a photo's last result).
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var showAdvanced = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Output size") {
                    Picker("Size", selection: $model.sizeChoice) {
                        ForEach(AppModel.SizeChoice.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if model.sizeChoice == .custom {
                        LabeledContent {
                            HStack(spacing: 6) {
                                dimensionField("Width", text: $model.customWidth)
                                Text("×").foregroundStyle(.secondary)
                                dimensionField("Height", text: $model.customHeight)
                            }
                        } label: {
                            Text("Fit inside")
                            Text("Keeps the aspect ratio. Either can be blank.")
                        }
                    }
                }

                Section("Face restoration") {
                    Toggle("Restore faces", isOn: $model.faceEnabled)
                    if model.faceEnabled {
                        VStack(alignment: .leading) {
                            Slider(value: $model.restorationIntensity, in: 0...1) {
                                Text("Intensity")
                            } minimumValueLabel: {
                                Text("Subtle").font(.caption)
                            } maximumValueLabel: {
                                Text("Full").font(.caption)
                            }
                            Text("Lower keeps more of the real skin texture.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Section(isExpanded: $showAdvanced) {
                    if model.faceEnabled {
                        Toggle("Match original color (B&W / sepia safe)", isOn: $model.matchColor)
                        Toggle("Match film grain", isOn: $model.matchGrain)
                        Toggle("Skip already-sharp faces", isOn: $model.skipLargeFaces)
                    }
                    Toggle("Auto-contrast faded scans", isOn: $model.autoContrast)
                    Picker("Format", selection: $model.outputFormat) {
                        Text("Keep (PNG / JPEG)").tag(OutputFormat.keep)
                        Text("PNG").tag(OutputFormat.png)
                        Text("JPEG").tag(OutputFormat.jpeg)
                    }
                    if model.outputFormat == .jpeg {
                        Stepper("JPEG quality: \(model.jpegQuality)", value: $model.jpegQuality, in: 1...100, step: 5)
                    }
                    Toggle("Overwrite existing outputs", isOn: $model.overwrite)
                    Toggle("Include subfolders", isOn: $model.includeSubfolders)
                } header: {
                    // The whole header toggles, not just the chevron.
                    Text("Advanced")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation { showAdvanced.toggle() } }
                }
            }
            .formStyle(.grouped)
        }
    }

    /// A pixel-count field: shows its name until filled in, and accepts digits only.
    private func dimensionField(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text, prompt: Text(title))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: 64)
            .onChange(of: text.wrappedValue) { _, new in
                let digits = new.filter { $0.isASCII && $0.isNumber }
                if digits != new { text.wrappedValue = digits }
            }
    }
}
