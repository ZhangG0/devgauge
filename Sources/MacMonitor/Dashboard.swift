#if os(macOS)
import SwiftUI
import Charts
import MonitorCore
import ServiceManagement
import UniformTypeIdentifiers

struct Dashboard: View {
    enum Page: String, CaseIterable, Identifiable {
        case overview, devices, usage, performance, network, settings
        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .overview: "Overview"
            case .devices: "Devices"
            case .usage: "AI Usage"
            case .performance: "AI Performance"
            case .network: "Network"
            case .settings: "Settings"
            }
        }

        var icon: String {
            switch self {
            case .overview: "gauge.with.dots.needle.33percent"
            case .devices: "desktopcomputer"
            case .usage: "chart.bar.xaxis"
            case .performance: "waveform.path.ecg"
            case .network: "network"
            case .settings: "gearshape"
            }
        }
    }

    @ObservedObject var model: Model
    @ObservedObject var group: DeviceGroup
    @State private var page: Page? = .overview

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                ForEach(Page.allCases) { page in
                    Label(page.title, systemImage: page.icon).tag(page)
                }
            }.listStyle(.sidebar).navigationSplitViewColumnWidth(min: 150, ideal: 175)
        } detail: {
            let current = page ?? .overview
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(current.title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    switch current {
                    case .overview: overview
                    case .devices: DevicesView(group: group, model: model)
                    case .usage: UsageAnalysisView(model: model)
                    case .performance: CodexPerformance(model: model)
                    case .network: NetworkDetail(model: model)
                    case .settings: DashboardSettings(model: model, group: group)
                    }
                }
                .frame(maxWidth: 900, alignment: .leading)
                .padding(24)
            }
            .monospacedDigit()
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox("This Mac") { SystemReadings(model: model).padding(.vertical, 6) }
            GroupBox("Live traffic") { TrafficReadings(model: model).padding(.vertical, 6) }
            GroupBox("Codex · Local log") {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Today · UTC", value: model.usage?.today.total.formatted() ?? "—")
                    LabeledContent("Last 7 days", value: model.usage?.week.total.formatted() ?? "—")
                    LabeledContent("All recorded usage", value: model.usage?.all.total.formatted() ?? "—")
                    if let updated = model.usageUpdated {
                        LabeledContent { Text(updated, style: .relative) } label: { Text("Last refresh") }
                    }
                }.padding(.vertical, 6)
            }
        }
    }
}

struct SystemReadings: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            LabeledContent("CPU", value: Self.ratio(model.hardware?.cpu_active_ratio))
            LabeledContent("GPU", value: Self.ratio(model.hardware?.gpu_active_ratio))
            let memory = model.hardware?.memory
            LabeledContent("Memory", value: Self.memoryValue(used: memory?.ram_usage, total: memory?.ram_total))
            LabeledContent("Disk", value: model.disk)
            if let temperature = model.hardware?.temp?.cpu_temp_avg {
                LabeledContent("CPU temperature", value: temperature.formatted(.number.precision(.fractionLength(1))) + " °C")
            }
            HardwareNotices(model: model)
        }
    }

    static func ratio(_ value: Double?) -> String {
        value?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
    }
    static func memoryValue(used: Double?, total: Double?) -> String {
        guard let used, let total else { return "—" }
        let a = (used / 1_073_741_824).formatted(.number.precision(.fractionLength(1)))
        let b = (total / 1_073_741_824).formatted(.number.precision(.fractionLength(1)))
        return "\(a) / \(b) GiB"
    }
}

struct HardwareNotices: View {
    @ObservedObject var model: Model

    var body: some View {
        Group {
            if let pressure = model.hardware?.memory?.pressure_level, pressure >= 2 {
                Label("Elevated memory pressure", systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.thermal.isEmpty { Text(model.thermal).font(.caption).foregroundStyle(.secondary) }
            if model.hardwareError {
                Label("Hardware data unavailable. Check macmon.", systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct TrafficReadings: View {
    @ObservedObject var model: Model

    var body: some View {
        LabeledContent("Live traffic", value: model.traffic.map {
            "↓ \(Self.rate($0.downloadBytesPerSecond))   ↑ \(Self.rate($0.uploadBytesPerSecond))"
        } ?? "—")
    }

    static func rate(_ bytes: Double) -> String {
        if bytes >= 1_048_576 { return "\((bytes / 1_048_576).formatted(.number.precision(.fractionLength(1)))) MiB/s" }
        return "\((bytes / 1024).formatted(.number.precision(.fractionLength(0)))) KiB/s"
    }
}

struct NetworkDetail: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            TrafficReadings(model: model)
            Divider()
            HStack {
                Text("Bandwidth test").font(.headline)
                Spacer()
                if model.networkRunning {
                    ProgressView().controlSize(.small).accessibilityLabel("Bandwidth test in progress")
                    Button("Cancel") { model.cancelNetwork() }
                } else {
                    Button("Run Bandwidth Test") { Task { await model.speedTest() } }
                        .disabled(model.codexRunning)
                }
            }
            bandwidth("Download", value: model.network?.downloadMbps, quality: model.network?.downloadQuality)
            bandwidth("Upload", value: model.network?.uploadMbps, quality: model.network?.uploadQuality)
            LabeledContent("Idle HTTPS latency", value: metric(model.network?.idleMs, unit: "ms"))
            if let date = model.network?.date {
                Text("Last test \(date, format: .dateTime.month().day().hour().minute())")
                    .foregroundStyle(.secondary)
            }
            if model.networkError {
                Label("The bandwidth test or save failed. Retry when connected.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            } else if let result = model.network, result.downloadMbps == nil || result.uploadMbps == nil || result.idleMs == nil {
                Label("The test returned partial results.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(model.networkIssues.enumerated()), id: \.offset) { _, issue in
                HStack {
                    Text(phase(issue.phase))
                    Text("·")
                    Text(reason(issue.reason))
                }.font(.caption).foregroundStyle(.secondary)
            }
            Text("The manual test exchanges up to about 22 MB in each direction with Cloudflare. A single connection estimates bandwidth to that endpoint.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func bandwidth(_ title: LocalizedStringKey, value: Double?,
                           quality: NetworkResult.BandwidthQuality?) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                Text(metric(value, unit: "Mbps"))
                if let note = bandwidthNote(quality) {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
        } label: { Text(title) }
    }

    private func bandwidthNote(_ quality: NetworkResult.BandwidthQuality?) -> LocalizedStringKey? {
        switch quality {
        case .shortSample: "Short sample · approximate"
        case .variableSamples: "Variable samples · approximate"
        case .elapsedTiming: "Includes request overhead · approximate"
        case .adequateSample, nil: nil
        }
    }

    private func phase(_ phase: NetworkResult.Issue.Phase) -> LocalizedStringKey {
        switch phase {
        case .idleLatency: "Idle HTTPS latency"
        case .download: "Download"
        case .upload: "Upload"
        }
    }

    private func reason(_ reason: NetworkResult.Issue.Reason) -> LocalizedStringKey {
        switch reason {
        case .timedOut: "Timed out"
        case .offline: "Disconnected"
        case .server: "Endpoint error"
        case .invalidResponse: "Invalid response"
        case .transport: "Connection failed"
        }
    }

    private func metric(_ value: Double?, unit: String) -> String {
        guard let value else { return "—" }
        return "\(value.formatted(.number.precision(.fractionLength(1)))) \(unit)"
    }
}

struct DashboardSettings: View {
    @ObservedObject var model: Model
    @ObservedObject var group: DeviceGroup
    @State private var loginState = SMAppService.mainApp.status
    @State private var loginError = false
    @AppStorage("alertsEnabled") private var alerts = false
    @AppStorage("diskAlertThreshold") private var diskThreshold = 10
    @AppStorage("quotaAlertThreshold") private var quotaThreshold = 10
    @State private var exportError = false
    @State private var clearError = false
    @State private var showClearConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox("Collection") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Menu bar metric", selection: $model.menuMetric) {
                        Text("Icon").tag("icon")
                        Text("CPU").tag("cpu")
                        Text("Memory").tag("memory")
                        Text("Live download").tag("network")
                    }
                    Picker("While a window is open", selection: $model.foregroundInterval) {
                        ForEach([1, 2, 5, 10], id: \.self) { Text("\($0) s").tag($0) }
                    }
                    Toggle("Collect hardware with windows closed", isOn: $model.backgroundSampling)
                    Picker("Background interval", selection: $model.backgroundInterval) {
                        ForEach([15, 30, 60, 120], id: \.self) { Text("\($0) s").tag($0) }
                    }.disabled(!model.backgroundSampling)
                    Toggle("Open at login", isOn: Binding(
                        get: { loginState == .enabled || loginState == .requiresApproval },
                        set: setLogin
                    ))
                    if loginState == .requiresApproval {
                        Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    if loginError { Text("Could not update the login item.").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            }
            GroupBox("Device identity") {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("Shared alias", text: $group.name)
                        .onSubmit { Task { await group.exchange(model) } }
                    Picker("Device type", selection: $group.deviceType) {
                        ForEach(["Mac", "Mac mini", "MacBook", "iMac", "Mac Studio", "Mac Pro"], id: \.self) { Text($0) }
                    }
                    Text("Use an alias you are comfortable sharing with people who can access your selected folder.")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            }
            GroupBox("Notifications") {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Memory, disk and quota alerts", isOn: $alerts)
                        .onChange(of: alerts) { if alerts { Task { await MonitorAlerts.requestAuthorization() } } }
                    Stepper("Alert below \(diskThreshold)% disk free", value: $diskThreshold, in: 1...50)
                    Stepper("Alert below \(quotaThreshold)% quota remaining", value: $quotaThreshold, in: 1...50)
                    Text("The app checks quota alerts when you refresh limits. macOS Focus controls delivery.")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            }
            GroupBox("Local data") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Import local Codex usage", isOn: $model.usageImportEnabled)
                        .disabled(model.clearingUsage)
                        .onChange(of: model.usageImportEnabled) {
                            if model.usageImportEnabled { Task { await model.refreshUsage() } }
                        }
                    HStack {
                        Button("Export Daily Usage…", action: export)
                        Button("Clear Usage…", role: .destructive) { showClearConfirmation = true }
                            .disabled(model.clearingUsage)
                    }
                    if clearError { Text("Could not clear the usage ledger.").foregroundStyle(.secondary) }
                    if exportError { Text("Could not export local usage.").foregroundStyle(.secondary) }
                    Text("Exports numerical UTC totals. Import checkpoints and shared device data stay out of the file.")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: 590, alignment: .leading)
        .onAppear { loginState = SMAppService.mainApp.status }
        .confirmationDialog("Clear Mac Monitor usage?", isPresented: $showClearConfirmation) {
            Button("Clear Usage and Pause Import", role: .destructive) {
                Task {
                    do { try await model.clearUsage(); clearError = false }
                    catch { clearError = true }
                }
            }
        } message: {
            Text("This clears the active ledger and its recovery copy. Original Codex logs stay on disk. Resuming import can rebuild the history still available in those logs.")
        }
    }

    private func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginError = false
        } catch { loginError = true }
        loginState = SMAppService.mainApp.status
    }

    private func export() {
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = [.json]
        dialog.nameFieldStringValue = "mac-monitor-usage-utc.json"
        dialog.begin { response in
            guard response == .OK, let url = dialog.url else { return }
            Task {
                do {
                    try await Task.detached(priority: .utility) {
                        guard let usage = try LocalStore.loadUsageAnalysis() else { throw CocoaError(.fileNoSuchFile) }
                        try LocalStore.save(usage.days, to: url)
                    }.value
                    exportError = false
                } catch { exportError = true }
            }
        }
    }
}
#endif
