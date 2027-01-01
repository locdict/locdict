import LocDictCore
import SwiftUI

/// Dictation keys, and how the app behaves while dictating.
struct ControlsSettingsView: View {
    let model: AppModel

    /// Counts the attempts to switch off the last dictation key.
    @State private var refusals = 0

    var body: some View {
        SettingsForm {
            UnsavedWarning(model: model)
            if model.previousAppIsRunning { PreviousAppNote() }
            Section {
                Grid(alignment: .leading, horizontalSpacing: 32, verticalSpacing: 8) {
                    // Single keys on the left, pairs on the right.
                    row(.rightOption, .controlOption)
                    row(.rightCommand, .functionControl)
                    row(.rightShift, .functionOption)
                    row(.function, .functionCommand)
                }
                .toggleStyle(.checkbox)
                // The model keeps the last key. Its checkbox has to be drawn again to show that.
                .id(refusals)
                .frame(maxWidth: .infinity, alignment: .leading)
            } header: {
                Text("Dictation keys")
            } footer: {
                Text("At least one stays selected. Fn works only on Apple keyboards.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                Picker(selection: model.binding(\.mode)) {
                    Text("Hold").tag(TriggerMode.hold)
                    Text("Toggle").tag(TriggerMode.toggle)
                } label: {
                    ExplainedLabel("Mode", modeExplanation)
                }
                Picker(selection: model.binding(\.insertion)) {
                    Text("Typing").tag(InsertionStyle.typing)
                    Text("Clipboard (⌘V)").tag(InsertionStyle.paste)
                } label: {
                    ExplainedLabel("Insert text by", insertionExplanation)
                }
            }

            Section {
                SwitchRow(isOn: model.binding(\.soundsEnabled)) {
                    Text("Sounds at start and stop")
                } slider: {
                    Slider(value: model.binding(\.soundVolume), in: 0...1) {
                        Text("Volume")
                    } minimumValueLabel: {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    } onEditingChanged: { editing in
                        if !editing { model.actions.playSampleSound() }
                    }
                }
                Toggle("Mute other sound while dictating", isOn: model.binding(\.muteOutputWhileDictating))
                SwitchRow(isOn: model.binding(\.showStatusIndicator)) {
                    ExplainedLabel("Show status indicator", "A small display on screen while you dictate.")
                } slider: {
                    Slider(value: model.binding(\.statusIndicatorScale), in: AppSettings.statusIndicatorScaleRange) {
                        Text("Size")
                    } minimumValueLabel: {
                        Image(systemName: "textformat.size.smaller").foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Image(systemName: "textformat.size.larger").foregroundStyle(.secondary)
                    }
                    .onChange(of: model.settings.statusIndicatorScale) { model.actions.showSampleStatus() }
                }
                SwitchRow(isOn: model.binding(\.showsLivePreview)) {
                    ExplainedLabel(
                        "Show text while you speak",
                        "Read along in a small window. The text is inserted when you finish.")
                } slider: {
                    Slider(value: model.binding(\.previewTextSize), in: AppSettings.previewTextSizeRange) {
                        Text("Text size")
                    } minimumValueLabel: {
                        Image(systemName: "textformat.size.smaller").foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Image(systemName: "textformat.size.larger").foregroundStyle(.secondary)
                    }
                    // The size is chosen by looking at it: the window comes up with the example.
                    .onChange(of: model.settings.previewTextSize) { model.showsPreviewSample = true }
                }
                if model.settings.showsLivePreview {
                    // Nobody finds out while dictating that the window can be moved and resized.
                    LabeledContent {
                        Button(previewButtonTitle) { model.showsPreviewSample.toggle() }
                    } label: {
                        ExplainedLabel(
                            "Position and size",
                            "The window always appears where you last placed it, at the size you gave it.")
                    }
                }
            }
        }
    }

    private var previewButtonTitle: LocalizedStringKey {
        model.showsPreviewSample ? "Hide Window" : "Show Window"
    }

    private func row(_ left: TriggerKey, _ right: TriggerKey) -> some View {
        GridRow {
            checkbox(left)
            checkbox(right)
        }
    }

    private func checkbox(_ key: TriggerKey) -> some View {
        let isOn = Binding(
            get: { model.settings.triggerKeys.contains(key) },
            set: { selected in
                if !selected, model.settings.triggerKeys == [key] {
                    refusals += 1
                    return
                }
                model.change {
                    if selected { $0.triggerKeys.insert(key) } else { $0.triggerKeys.remove(key) }
                }
            }
        )
        return Toggle(key.label, isOn: isOn)
    }

    private var modeExplanation: LocalizedStringKey {
        switch model.settings.mode {
        case .hold: "Records as long as you hold the key."
        case .toggle: "Press once to start and again to stop."
        }
    }

    private var insertionExplanation: LocalizedStringKey {
        switch model.settings.insertion {
        case .typing: "Uses the clipboard only if typing is not possible."
        case .paste: "The previous clipboard is restored afterwards."
        }
    }
}

/// A switch with a slider in the same row. The slider is there only while the switch is on.
private struct SwitchRow<Label: View, SliderView: View>: View {
    @Binding var isOn: Bool
    @ViewBuilder var label: Label
    @ViewBuilder var slider: SliderView

    var body: some View {
        LabeledContent {
            HStack(spacing: 12) {
                if isOn { slider.frame(width: 170) }
                // The look the form gives a switch that has a row to itself.
                Toggle(isOn: $isOn) { label }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            .labelsHidden()
        } label: {
            label
        }
    }
}

extension TriggerKey {
    var label: LocalizedStringKey {
        switch self {
        case .rightOption: "Right Option ⌥"
        case .rightCommand: "Right Command ⌘"
        case .rightShift: "Right Shift ⇧"
        case .function: "Fn (Globe)"
        case .controlOption: "Control + Option"
        case .functionControl: "Fn + Control"
        case .functionOption: "Fn + Option"
        case .functionCommand: "Fn + Command"
        }
    }
}
