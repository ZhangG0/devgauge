#if os(macOS)
import SwiftUI
import Charts
import MonitorCore

struct CodexPerformance: View {
    private enum Metric: CaseIterable {
        case firstVisible, outputRate, duration

        var title: LocalizedStringKey {
            switch self {
            case .firstVisible: "First visible Token"
            case .outputRate: "Visible output rate"
            case .duration: "End-to-end time"
            }
        }

        var unit: String {
            switch self {
            case .firstVisible: "ms"
            case .outputRate: "Token/s"
            case .duration: "s"
            }
        }

        func value(in result: CodexResult) -> Double? {
            let value: Double?
            switch self {
            case .firstVisible: value = result.firstVisibleTokenMilliseconds
            case .outputRate: value = result.tokensPerSecond
            case .duration: value = result.durationSeconds
            }
            guard let value, value.isFinite, value >= 0 else { return nil }
            return value
        }
    }
    @ObservedObject var model: Model
    @State private var copiedDeviceCode = false
    @State private var showTest = false
    @State private var metric = Metric.firstVisible

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Codex").font(.headline)
                Spacer()
                if model.codexSignedIn {
                    Text("Signed in").font(.caption).foregroundStyle(.secondary)
                    Button(model.codexRunningAutomatically ? "Testing automatically…" : model.codexRunning ? "Testing…" : "Run Test…") { showTest = true }
                        .disabled(model.codexRunning || model.networkRunning || model.quotaBusy)
                } else if model.codexSigningIn {
                    Button("Cancel Sign-In") { model.cancelCodexLogin() }
                } else {
                    Button(model.codexChecking ? "Checking…" : "Sign In with ChatGPT") { model.signInToCodex() }
                        .disabled(model.codexChecking)
                }
            }
            if let code = model.codexDeviceCode {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Enter the device code on the OpenAI page and return here.").font(.caption)
                    HStack {
                        Text(code.userCode).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        Button(copiedDeviceCode ? "Copied" : "Copy") {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            copiedDeviceCode = pasteboard.setString(code.userCode, forType: .string)
                        }
                        .accessibilityLabel(copiedDeviceCode ? "Device code copied" : "Copy device code")
                        Spacer()
                        Link("Open Authorization Page", destination: code.verificationURL)
                    }
                }
            } else if model.codexSigningIn {
                Text("Requesting device code…").font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.codexLoginError { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                value("Visible output rate", number(model.codex?.tokensPerSecond, " Token/s", digits: 1))
                value("First visible Token", number(model.codex?.firstVisibleTokenMilliseconds, " ms"), trailing: true)
            }
            if let result = model.codex {
                Text("\(result.model ?? "Unknown model") · \(number(result.durationSeconds, " s", digits: 1)) · \(result.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if let tokens = result.totalModelTokens {
                    LabeledContent("Last test Token use", value: tokens.formatted())
                        .font(.caption)
                }
            }
            if let error = model.codexError { Text(error).font(.caption).foregroundStyle(.orange) }


            let measured = model.codexHistory.count
            let total = measured + model.failedCodexAttempts.count
            if total > 0 {
                Divider()
                LabeledContent("Samples", value: total.formatted())
                LabeledContent("Measured success rate", value: (Double(measured) / Double(total)).formatted(.percent))
            }
            if measured > 0 {
                Picker("Performance metric", selection: $metric) {
                    ForEach(Metric.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                let samples = model.codexHistory.compactMap { metric.value(in: $0) }.sorted()
                if !samples.isEmpty {
                    LabeledContent("P50 / P95", value: "\(percentile(samples, 0.50)) / \(percentile(samples, 0.95)) \(metric.unit)")
                    Chart(model.codexHistory, id: \.date) { result in
                        if let value = metric.value(in: result) {
                            PointMark(x: .value("Date", result.date), y: .value("Measurement", value))
                                .accessibilityValue("\(number(value, digits: 1)) \(metric.unit)")
                        }
                    }
                    .chartYAxisLabel(metric.unit)
                    .frame(height: 155)
                }
                Text("These are test samples from the past seven days. Compare similar models and use the Network page to inspect connection conditions.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.codexSignedIn {
                Divider()
                QuotaView(model: model)
            }
            Divider()
            CopilotQuotaView()
        }
        .monospacedDigit()
        .confirmationDialog("Run a Codex performance test?", isPresented: $showTest) {
            Button("Run Test") { Task { await model.benchmarkCodex() } }
        } message: {
            Text("This sends one synthetic prompt and may consume subscription quota.")
        }
        .onChange(of: model.codexDeviceCode?.userCode) { copiedDeviceCode = false }
        .task {
            if !model.codexSignedIn { await model.refreshCodexAccount() }
            if model.codexSignedIn { await model.refreshQuotaIfNeeded() }
            await model.benchmarkCodex(automatically: true)
        }
    }

    private func percentile(_ sorted: [Double], _ fraction: Double) -> String {
        let index = max(0, Int(ceil(Double(sorted.count) * fraction)) - 1)
        return number(sorted[index])
    }

    private func value(_ label: LocalizedStringKey, _ amount: String, trailing: Bool = false) -> some View {
        VStack(alignment: trailing ? .trailing : .leading) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(amount).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
    }

    private func number(_ value: Double?, _ suffix: String = "", digits: Int = 0) -> String {
        guard let value, value.isFinite else { return "—" }
        return value.formatted(.number.precision(.fractionLength(digits))) + suffix
    }
}
#endif
