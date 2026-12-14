import SwiftUI

struct PairPlayStationSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var mode: Int = 0 // 0 = Link Device PIN, 1 = Manual Keys
    @State private var consoleName = "My PS5"
    @State private var host = ""
    @State private var isPS5 = true
    @State private var psnAccountId = ""
    @State private var pin = ""
    @State private var registKey = ""
    @State private var morningKey = ""

    @State private var isPairing = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "playstation.logo")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.blue)
                Text("Add PlayStation (libchiaki)")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
            }

            Picker("Mode", selection: $mode) {
                Text("Pair with 8-Digit PIN").tag(0)
                Text("Enter Registration Keys").tag(1)
            }
            .pickerStyle(.segmented)

            Form {
                TextField("Console Name", text: $consoleName)
                TextField("PS5 / PS4 IP or Hostname", text: $host)
                Toggle("PlayStation 5 (HEVC + DualSense)", isOn: $isPS5)
                TextField("PSN Account ID (base64)", text: $psnAccountId)

                if mode == 0 {
                    TextField("8-Digit Link Device PIN", text: $pin)
                    Text("On your PS5: Settings → System → Remote Play → Link Device")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    TextField("Registration Key (rp_regist_key)", text: $registKey)
                    TextField("Morning / RP-Key (base64)", text: $morningKey)
                }
            }
            .formStyle(.grouped)

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Spacer()

                if isPairing {
                    ProgressView().controlSize(.small)
                }

                Button(mode == 0 ? "Pair Console" : "Save Console") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isPairing || host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func submit() {
        errorText = nil
        if mode == 0 {
            isPairing = true
            Task {
                do {
                    try await appState.pairPlayStation(
                        name: consoleName,
                        host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                        isPS5: isPS5,
                        psnAccountIdBase64: psnAccountId,
                        pin: pin
                    )
                    isPairing = false
                    dismiss()
                } catch {
                    isPairing = false
                    errorText = error.localizedDescription
                }
            }
        } else {
            let reg = RegisteredPlayStationConsole(
                name: consoleName.isEmpty ? "PlayStation 5" : consoleName,
                host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                isPS5: isPS5,
                psnAccountIdBase64: psnAccountId.trimmingCharacters(in: .whitespacesAndNewlines),
                registKeyHex: registKey.trimmingCharacters(in: .whitespacesAndNewlines),
                morningBase64: morningKey.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            Task {
                await appState.saveManualPlayStation(reg)
                dismiss()
            }
        }
    }
}
