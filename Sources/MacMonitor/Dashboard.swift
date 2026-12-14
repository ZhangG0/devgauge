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
    @State private var stackOverviewSummaries = false

    var body: some View {
        NavigationSplitView {
            List(selection: $model.dashboardPage) {
                ForEach(Page.allCases) { page in
                    Label(page.title, systemImage: page.icon).tag(page)
                }
            }.listStyle(.sidebar).navigationSplitViewColumnWidth(min: 150, ideal: 175)
        } detail: {
            let current = model.dashboardPage ?? .overview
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
                .frame(maxWidth: .infinity)
            }
            .monospacedDigit()
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 20) {
            SystemReadings(model: model)
            if stackOverviewSummaries {
                VStack(spacing: 12) {
                    trafficSummary
                    usageSummary
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    trafficSummary.frame(minWidth: 175, maxWidth: .infinity)
                    usageSummary.frame(minWidth: 248, maxWidth: .infinity)
                }
            }
            if group.folder != nil {
                peerOverview
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width < 175 + 248 + 12
        } action: { stackOverviewSummaries = $0 }
    }

    private var peerOverview: some View {
        let peers = group.devices.filter { $0.id != group.id && !group.hidden.contains($0.id) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Other Macs", systemImage: "desktopcomputer")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Open Devices") { model.dashboardPage = .devices }
            }
            if peers.isEmpty {
                Text("Waiting for device snapshots…")
                    .foregroundStyle(.secondary)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 255), spacing: 12, alignment: .top)], spacing: 12) {
                        ForEach(peers) { peer in
                            PeerOverviewCard(peer: peer, now: timeline.date)
                        }
                    }
                }
            }
        }
    }

    private var trafficSummary: some View {
        OverviewCard("Live traffic", icon: "arrow.up.arrow.down") {
            HStack(alignment: .top, spacing: 10) {
                transfer("Download", icon: "arrow.down", bytes: model.traffic?.downloadBytesPerSecond)
                transfer("Upload", icon: "arrow.up", bytes: model.traffic?.uploadBytesPerSecond)
            }
            if let test = model.network {
                Divider()
                LabeledContent("Last bandwidth test", value: test.date.formatted(.dateTime.month().day().hour().minute()))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 10) {
                    bandwidth("Download", speed: test.downloadMbps)
                    bandwidth("Upload", speed: test.uploadMbps)
                }
                if let latency = test.idleMs {
                    LabeledContent("Idle HTTPS latency", value: latency.formatted(.number.precision(.fractionLength(1))) + " ms")
                        .font(.caption)
                }
            }
        }
    }

    private func bandwidth(_ title: LocalizedStringKey, speed: Double?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(speed.map { $0.formatted(.number.precision(.fractionLength(1))) + " Mbps" } ?? "—")
                .font(.subheadline.weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func transfer(_ title: LocalizedStringKey, icon: String, bytes: Double?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(bytes.map(TrafficReadings.rate) ?? "—")
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var usageSummary: some View {
        OverviewCard("Codex · Local log", icon: "waveform.path.ecg") {
            VStack(alignment: .leading, spacing: 9) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Today").font(.caption).foregroundStyle(.secondary)
                    TimelineView(.everyMinute) { _ in
                        TokenCountText(value: model.usage?.localTokenTotal(on: Date()))
                            .font(.title.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                    }
                }
                .accessibilityElement(children: .combine)
                Divider()
                LabeledContent { TokenCountText(value: model.usage?.week.total) } label: { Text("Last 7 days") }
                if let daily = model.usage?.daily, !daily.isEmpty {
                    LabeledContent { TokenCountText(value: daily.reduce(0, +)) } label: { Text("Last 30 days") }
                    recentUsageChart(daily)
                }
                LabeledContent { TokenCountText(value: model.usage?.all.total) } label: { Text("All recorded usage") }
                if let updated = model.usageUpdated {
                    LabeledContent { Text(updated, style: .relative) } label: { Text("Last refresh") }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func recentUsageChart(_ daily: [Int64]) -> some View {
        Chart(daily.indices, id: \.self) { index in
            BarMark(x: .value("Day", index), y: .value("Token", daily[index]))
                .foregroundStyle(index == daily.indices.last ? Color.accentColor : Color.accentColor.opacity(0.42))
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .frame(height: 40)
        .accessibilityHidden(true)
    }

}

struct TokenCountText: View {
    @Environment(\.locale) private var locale
    let value: Int64?

    var body: some View {
        if let value {
            let exact = value.formatted(.number.locale(locale))
            let compact = value >= 10_000
                ? value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(locale))
                : exact
            Text(compact)
                .help(exact)
                .accessibilityLabel(exact)
        } else {
            Text("—")
        }
    }
}

private struct OverviewCard<Content: View>: View {
    private let title: Text
    private let icon: String
    private let content: Content

    init(_ title: LocalizedStringKey, icon: String, @ViewBuilder content: () -> Content) {
        self.init(title: Text(title), icon: icon, content: content)
    }

    init(title: Text, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label { title } icon: { Image(systemName: icon) }
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct PeerOverviewCard: View {
    let peer: DevicePeer
    let now: Date

    var body: some View {
        let device = peer.snapshot
        OverviewCard(title: Text(device.displayName), icon: device.deviceType == "MacBook" ? "laptopcomputer" : "desktopcomputer") {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { freshness }
                VStack(alignment: .leading, spacing: 4) { freshness }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if device.hasHardware {
                HStack(spacing: 8) {
                    reading("CPU", value: SystemReadings.ratio(device.cpu))
                    reading("GPU", value: SystemReadings.ratio(device.gpu))
                    reading("Memory", value: device.ramGiB.map {
                        $0.formatted(.number.precision(.fractionLength(1))) + " GiB"
                    } ?? "—")
                }
            } else {
                Text(device.collecting == true ? "Waiting for hardware" : "Hardware collection paused")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if device.availableDiskBytes != nil || device.download != nil || device.upload != nil {
                VStack(alignment: .leading, spacing: 5) {
                    if let bytes = device.availableDiskBytes {
                        LabeledContent("Disk available", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                    }
                    if let bytes = device.download {
                        LabeledContent("Download", value: TrafficReadings.rate(bytes))
                    }
                    if let bytes = device.upload {
                        LabeledContent("Upload", value: TrafficReadings.rate(bytes))
                    }
                }
                .font(.caption)
            }
            if device.today != nil || device.week != nil || device.month != nil {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("Codex Token").font(.caption.weight(.semibold))
                    LabeledContent(Ledger.day(device.date) == Ledger.day(now) ? "Today · UTC" : "Snapshot day · UTC",
                                   value: device.today?.formatted() ?? "—")
                    LabeledContent("Last 7 days", value: device.week?.formatted() ?? "—")
                    LabeledContent("Last 30 days", value: device.month?.formatted() ?? "—")
                }
                .font(.caption)
            }
        }
    }

    @ViewBuilder private var freshness: some View {
        DevicePeerStatus(peer: peer, now: now)
        Text(peer.snapshot.date, style: .relative)
    }

    private func reading(_ title: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct SystemReadings: View {
    @ObservedObject var model: Model
    @State private var compactTiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("This Mac", systemImage: "desktopcomputer")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let sample = model.sampledAt {
                    Text("Last hardware sample \(sample, style: .relative)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !model.hardwareError {
                    Text(model.collecting ? "Waiting for hardware" : "Hardware collection paused")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if compactTiles {
                VStack(spacing: 10) {
                    HStack(spacing: 10) { cpu; gpu }
                    HStack(spacing: 10) { memory; disk }
                }
            } else {
                HStack(spacing: 10) {
                    cpu.frame(minWidth: 122)
                    gpu.frame(minWidth: 122)
                    memory.frame(minWidth: 122)
                    disk.frame(minWidth: 122)
                }
            }
            if let temperature = model.hardware?.temp?.cpu_temp_avg {
                HStack(spacing: 6) {
                    Label("CPU temperature", systemImage: "thermometer.medium")
                    Text(temperature.formatted(.number.precision(.fractionLength(1))) + " °C")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }
            HardwareNotices(model: model)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width < 4 * 122 + 3 * 10
        } action: { compactTiles = $0 }
    }

    private var cpu: some View {
        tile("CPU", icon: "cpu", value: Self.ratio(model.hardware?.cpu_active_ratio),
             level: model.hardware?.cpu_active_ratio, status: model.cpuLoad.status)
    }

    private var gpu: some View {
        tile("GPU", icon: "square.stack.3d.up", value: Self.ratio(model.hardware?.gpu_active_ratio),
             level: model.hardware?.gpu_active_ratio, status: model.gpuLoad.status)
    }

    private var memory: some View {
        let reading = model.hardware?.memory
        let level = reading.flatMap { value -> Double? in
            guard let used = value.ram_usage, let total = value.ram_total, total > 0 else { return nil }
            return used / total
        }
        return tile("Memory", icon: "memorychip", value: Self.memoryValue(used: reading?.ram_usage, total: reading?.ram_total),
                    level: level, status: .memory(pressure: reading?.pressure_level))
    }

    private var disk: some View {
        tile("Disk available", icon: "internaldrive", value: model.availableDisk,
             level: model.diskFreePercent, status: .disk(free: model.diskFreePercent))
            .help(model.disk)
    }

    private func tile(_ title: LocalizedStringKey, icon: String, value: String, level: Double?,
                      status: HardwareStatus) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HardwareReadingTitle(title: title, icon: icon, status: status)
            Text(value)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            HardwareReadingBar(level: level, status: status)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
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

private extension HardwareStatus {
    var tint: Color {
        switch self {
        case .unavailable: .gray
        case .normal: .blue
        case .elevated: .orange
        case .critical: .red
        }
    }
}

struct HardwareReadingTitle: View {
    let title: LocalizedStringKey
    let icon: String
    let status: HardwareStatus

    var body: some View {
        HStack(spacing: 5) {
            Label(title, systemImage: icon)
                .foregroundStyle(.secondary)
            if status == .elevated || status == .critical {
                Image(systemName: status == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle")
                    .foregroundStyle(status.tint)
                    .accessibilityLabel(status == .critical ? Text("Critical") : Text("Elevated"))
            }
        }
        .font(.caption.weight(.medium))
    }
}

struct HardwareReadingBar: View {
    let level: Double?
    let status: HardwareStatus

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.09))
                if let level, level.isFinite {
                    Capsule().fill(status.tint)
                        .frame(width: proxy.size.width * min(1, max(0, level)))
                }
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

struct HardwareNotices: View {
    @ObservedObject var model: Model

    var body: some View {
        Group {
            if let pressure = model.hardware?.memory?.pressure_level, pressure >= 1 {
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
                    Text("The app checks quota alerts when you check remaining quota. macOS Focus controls delivery.")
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
            GroupBox("AI Performance") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Automatically test Codex speed", isOn: $model.automaticCodexTests)
                    Text("When you open the panel or AI Performance, a test may send one synthetic prompt at most once every 24 hours and use subscription quota.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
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
        let completed: (NSApplication.ModalResponse) -> Void = { response in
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
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            dialog.beginSheetModal(for: window, completionHandler: completed)
        } else {
            dialog.begin(completionHandler: completed)
        }
    }
}
#endif
