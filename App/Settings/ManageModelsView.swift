import LocDictCore
import SwiftUI

/// The list of models: download, cancel, remove.
struct ManageModelsView: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var toDownload: ModelRow?
    @State private var toRemove: ModelRow?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Models") {
                    ForEach(model.models) { row in
                        ModelRowView(
                            row: row,
                            isInUse: row.id == model.modelInUse,
                            failure: model.downloadFailures[row.id],
                            download: { toDownload = row },
                            cancel: { model.actions.cancelInstall(row.id) },
                            remove: { toRemove = row }
                        )
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 520)
        .fixedSize()
        .confirmationDialog(
            "Download “\(toDownload?.descriptor.name ?? "")”?",
            isPresented: isPresented($toDownload), presenting: toDownload
        ) { row in
            Button("Download") { model.actions.installModel(row.id) }
        } message: { row in
            if let bytes = row.descriptor.downloadBytes {
                Text("\(bytes, format: .byteCount(style: .file)) will be downloaded from the internet.")
            } else {
                Text("macOS downloads the language pack for the language you dictate in.")
            }
        }
        .confirmationDialog(
            "Remove “\(toRemove?.descriptor.name ?? "")”?",
            isPresented: isPresented($toRemove), presenting: toRemove
        ) { row in
            Button("Remove", role: .destructive) { model.actions.removeModel(row.id) }
        } message: { _ in
            Text("You can download it again at any time.")
        }
    }

    private func isPresented(_ row: Binding<ModelRow?>) -> Binding<Bool> {
        Binding(get: { row.wrappedValue != nil }, set: { if !$0 { row.wrappedValue = nil } })
    }
}

private struct ModelRowView: View {
    let row: ModelRow
    let isInUse: Bool
    /// Why the last download did not work, if it did not.
    let failure: DownloadFailure?
    let download: () -> Void
    let cancel: () -> Void
    let remove: () -> Void

    var body: some View {
        LabeledContent {
            HStack(spacing: 12) { trailing }
        } label: {
            Text(verbatim: row.descriptor.name)
            details
            switch failure {
            case .notEnoughSpace: StateLabel("Not enough free space for the download.", isGood: false)
            case .other: StateLabel("The download did not work. Please check the internet connection.", isGood: false)
            case nil: EmptyView()
            }
        }
    }

    /// Size and remarks in one line.
    private var details: Text {
        var parts: [Text] = []
        if let bytes = row.descriptor.downloadBytes {
            parts.append(Text(bytes, format: .byteCount(style: .file)))
        } else {
            parts.append(Text("Part of macOS"))
        }
        if row.isRecommended { parts.append(Text("Recommended")) }
        // The one model marked like this is also the one measured as the most accurate.
        if row.descriptor.highEnergy { parts.append(Text("Uses more energy, but is more accurate")) }
        return parts.dropFirst().reduce(parts[0]) { Text("\($0) · \($1)") }
    }

    @ViewBuilder
    private var trailing: some View {
        switch row.state {
        case .notInstalled:
            Button("Download…", action: download)
        case .downloading(let fraction):
            ProgressView(value: fraction)
                .frame(width: 100)
                .accessibilityLabel("Downloading")
            Text(fraction, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
            Button("Cancel", action: cancel)
        case .verifying:
            ProgressView().controlSize(.small)
            Text("Checking files")
        case .removing:
            ProgressView().controlSize(.small)
            Text("Removing…")
        case .installed:
            if isInUse {
                Text("In use")
            } else if row.descriptor.downloadBytes != nil {
                Text("Downloaded")
            }
            // The model in use is protected.
            if row.descriptor.downloadBytes != nil, !isInUse {
                Button("Remove…", action: remove)
            }
        case .damaged:
            StateLabel("Damaged", isGood: false)
            Button("Download Again…", action: download)
        case .unavailable(let reason):
            Text(explanation(of: reason))
        }
    }

    private func explanation(of reason: EngineUnavailableReason) -> LocalizedStringKey {
        switch reason {
        case .systemTooOld: "Needs a newer macOS"
        case .insufficientMemory: "Needs more memory"
        case .modelDamaged: "Damaged"
        case .other: "Not available"
        }
    }
}
