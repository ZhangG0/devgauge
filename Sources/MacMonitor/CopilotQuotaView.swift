#if os(macOS)
import SwiftUI
import MonitorCore

struct CopilotQuotaView: View {
    @AppStorage("copilotNodePath") private var node = ""
    @AppStorage("copilotSDKPath") private var sdk = ""
    @AppStorage("copilotCLIPath") private var cli = ""
    @State private var quota: SubscriptionQuota?
    @State private var query: Task<Void, Never>?
    @State private var message: LocalizedStringKey?
    @State private var showConfiguration = false

    private var configured: Bool { !node.isEmpty && !sdk.isEmpty && !cli.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("GitHub Copilot").font(.headline)
                Spacer()
                if configured {
                    if let query {
                        Button("Cancel") { query.cancel() }
                    } else {
                        Button("Check Remaining Quota", action: read)
                    }
                }
                Button("Configure…") { showConfiguration = true }
                    .disabled(query != nil)
            }
            if let message {
                Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if let quota { SubscriptionQuotaRows(overview: quota) }
            else if !configured {
                Text("Optional. Select Node.js and the official Copilot SDK and CLI you installed locally.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showConfiguration) {
            VStack(alignment: .leading, spacing: 14) {
                Text("GitHub Copilot paths").font(.headline)
                Text("Select trusted local installations. The quota check uses the CLI’s existing authorization.")
                    .fixedSize(horizontal: false, vertical: true)
                selector("Node.js", path: $node, directory: false)
                selector("Copilot SDK package", path: $sdk, directory: true)
                selector("Copilot CLI", path: $cli, directory: false)
                HStack {
                    Button("Forget Paths") {
                        node = ""
                        sdk = ""
                        cli = ""
                        quota = nil
                        message = nil
                    }
                    Spacer()
                    Button("Done") { showConfiguration = false }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 460)
        }
        .onDisappear { query?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            query?.cancel()
        }
    }

    private func selector(_ title: LocalizedStringKey, path: Binding<String>, directory: Bool) -> some View {
        LabeledContent {
            Button {
                let picker = NSOpenPanel()
                picker.canChooseFiles = !directory
                picker.canChooseDirectories = directory
                picker.allowsMultipleSelection = false
                picker.prompt = String(localized: "Choose")
                picker.begin { response in
                    guard response == .OK, let url = picker.url else { return }
                    path.wrappedValue = url.path
                    quota = nil
                    message = nil
                }
            } label: {
                if path.wrappedValue.isEmpty { Text("Choose…") }
                else { Text(URL(fileURLWithPath: path.wrappedValue).lastPathComponent) }
            }
        } label: { Text(title) }
    }

    private func read() {
        let configuration = CopilotQuota.Configuration(nodePath: node, sdkPath: sdk, cliPath: cli)
        message = nil
        query = Task {
            defer { query = nil }
            do {
                quota = try await CopilotQuota(configuration: configuration).readQuotaCancellable()
            } catch is CancellationError {
                return
            } catch CopilotQuotaError.prerequisitesMissing {
                message = "Check the Node.js, SDK and CLI paths."
            } catch CopilotQuotaError.unsupportedSDK {
                message = "The selected SDK does not support the official quota method."
            } catch CopilotQuotaError.noQuotaAvailable {
                quota = nil
                message = "Copilot returned no quota buckets for the current authorization."
            } catch CopilotQuotaError.timedOut {
                message = "The Copilot quota request timed out."
            } catch {
                message = "Could not fetch Copilot limits. Check the CLI’s authorization and network."
            }
        }
    }
}
#endif
