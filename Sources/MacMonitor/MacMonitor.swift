#if os(macOS)
import SwiftUI
import AppKit
import Darwin
import Combine
import MonitorCore

@MainActor final class Model: ObservableObject {
    let group = DeviceGroup()
    @Published var dashboardPage: Dashboard.Page? = .overview
    private var usageDay: String?
    var currentUsage: UsageSummary? {
        guard usageImportEnabled, !usageError, usageDay == Ledger.day(Date()), let lastUsageRefresh,
              lastUsageRefresh.duration(to: .now) < .seconds(90) else { return nil }
        return usage
    }
    @Published var hardware: Hardware?
    private(set) var cpuLoad = SustainedHardwareLoad()
    private(set) var gpuLoad = SustainedHardwareLoad()
    @Published var traffic: Traffic?
    private var trafficSampler = TrafficSampler()
    @Published var disk: String = "—"
    private(set) var sampledAt: Date?
    @Published var collecting = false
    private var diskFree: Int64?
    private var diskCapacity: Int64?
    private var lastDiskRefresh: ContinuousClock.Instant?
    var availableDisk: String {
        guard let diskFree else { return "—" }
        return ByteCountFormatter.string(fromByteCount: diskFree, countStyle: .file)
    }
    var diskFreePercent: Double? {
        guard let diskFree, let diskCapacity, diskCapacity > 0 else { return nil }
        return Double(diskFree) / Double(diskCapacity)
    }
    @Published var thermal: String = ""
    @Published var network: NetworkResult?
    @Published var networkRunning = false
    @Published var networkError = false
    @Published private(set) var networkIssues: [NetworkResult.Issue] = []
    private var networkTask: Task<NetworkResult, Error>?
    @Published private(set) var quota: SubscriptionQuota?
    @Published private(set) var quotaBusy = false
    @Published private(set) var quotaError = false
    @Published var codex: CodexResult?
    @Published var codexRunning = false
    private(set) var codexRunningAutomatically = false
    @Published var automaticCodexTests = UserDefaults.standard.object(forKey: "automaticCodexTests") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automaticCodexTests, forKey: "automaticCodexTests") }
    }
    private var lastAutomaticCodexAttempt = UserDefaults.standard.object(forKey: "lastAutomaticCodexAttempt") as? Date
    @Published var codexError: String?
    @Published private(set) var codexSignedIn = false
    @Published private(set) var codexChecking = false
    @Published private(set) var codexSigningIn = false
    @Published private(set) var codexDeviceCode: CodexDeviceCode?
    @Published private(set) var codexLoginError: String?
    private var codexLogin: Task<Void, Never>?
    private var codexAccountTask: Task<Bool, Error>?
    private var codexBenchmarkTask: Task<CodexResult, Error>?
    private var codexQuotaTask: Task<SubscriptionQuota, Error>?
    private var lastQuotaAttempt: ContinuousClock.Instant?
    @Published private(set) var codexHistory: [CodexResult] = []
    @Published private(set) var failedCodexAttempts: [Date] = []
    @Published var usage: UsageSummary?
    @Published var usageBusy = false
    @Published var usageError = false
    @Published var hardwareError = false
    private var history: [NetworkResult] = []
    private var historyExpiry: Task<Void, Never>?
    private let retention: TimeInterval = 7 * 86_400
    private var lastUsageRefresh: ContinuousClock.Instant?
    private var lastFullUsageScan: ContinuousClock.Instant?
    private var lastUsageAttempt: ContinuousClock.Instant?
    private var rolloutWatch: RolloutWatch?
    private var usageImportTask: Task<UsageSummary, Error>?
    private var usageActive = false
    @Published private(set) var usageUpdated: Date?
    @Published var usageImportEnabled = UserDefaults.standard.object(forKey: "usageImportEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(usageImportEnabled, forKey: "usageImportEnabled") }
    }
    @Published private(set) var clearingUsage = false
    @Published var backgroundSampling = UserDefaults.standard.bool(forKey: "backgroundSampling") {
        didSet { UserDefaults.standard.set(backgroundSampling, forKey: "backgroundSampling") }
    }
    @Published var foregroundInterval = UserDefaults.standard.object(forKey: "foregroundInterval") as? Int ?? 1 {
        didSet { UserDefaults.standard.set(foregroundInterval, forKey: "foregroundInterval") }
    }
    @Published var backgroundInterval = UserDefaults.standard.object(forKey: "backgroundInterval") as? Int ?? 30 {
        didSet { UserDefaults.standard.set(backgroundInterval, forKey: "backgroundInterval") }
    }
    @Published var menuMetric = UserDefaults.standard.string(forKey: "menuMetric") ?? "icon" {
        didSet { UserDefaults.standard.set(menuMetric, forKey: "menuMetric") }
    }
    func stopSampling() {
        trafficSampler = TrafficSampler()
        traffic = nil
        cpuLoad = SustainedHardwareLoad()
        gpuLoad = SustainedHardwareLoad()
        hardware = nil
        disk = "—"
        diskFree = nil
        diskCapacity = nil
        lastDiskRefresh = nil
        thermal = ""
        sampledAt = nil
        hardwareError = false
    }

    func sampleHardware(interval: Int) async {
        while !Task.isCancelled {
            do {
                for try await sample in Collectors.hardwareStream(intervalMilliseconds: interval * 1000) {
                    guard !Task.isCancelled else { return }
                    let uptime = ProcessInfo.processInfo.systemUptime
                    cpuLoad.record(sample.cpu_active_ratio, at: uptime)
                    gpuLoad.record(sample.gpu_active_ratio, at: uptime)
                    hardware = sample
                    sampledAt = Date()
                    if hardwareError { hardwareError = false }
                }
            } catch {
                guard !Task.isCancelled else { return }
                cpuLoad = SustainedHardwareLoad()
                gpuLoad = SustainedHardwareLoad()
                if hardware != nil { hardware = nil }
                sampledAt = nil
                if !hardwareError { hardwareError = true }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func refreshLocalMetrics() {
        traffic = trafficSampler.sample()
        guard lastDiskRefresh.map({ $0.duration(to: .now) >= .seconds(30) }) ?? true else { return }
        lastDiskRefresh = .now
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let r = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]), let available = r.volumeAvailableCapacity, let total = r.volumeTotalCapacity {
            diskFree = Int64(available)
            diskCapacity = Int64(total)
            let availableText = ByteCountFormatter.string(fromByteCount: Int64(available), countStyle: .file)
            let totalText = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
            disk = String(localized: "\(availableText) free / \(totalText)")
        } else {
            diskFree = nil
            diskCapacity = nil
            disk = "—"
        }
        switch ProcessInfo.processInfo.thermalState { case .fair: thermal = String(localized: "Slightly elevated thermal pressure"); case .serious: thermal = String(localized: "Elevated thermal pressure"); case .critical: thermal = String(localized: "Critical thermal pressure"); default: thermal = "" }
    }
    func deviceSnapshot(id: UUID, name: String, type: String) -> DeviceSnapshot {
        let now = Date()
        let hardwareIsCurrent = sampledAt.map { now.timeIntervalSince($0) < Double(max(10, backgroundInterval * 3)) } == true
        let usage = currentUsage
        let state: DeviceSnapshot.CodexCollection
        if !usageImportEnabled { state = .paused }
        else if usageError { state = .unavailable }
        else if let usage {
            let hasRequestIssues = usage.nativeIssues.map {
                $0.ambiguousTransitions > 0 || $0.responseConflicts > 0 || $0.unpairedLegacySamples > 0 ||
                $0.capacityLimited > 0 || $0.malformedReceipts > 0
            } ?? false
            state = usage.conflicts > 0 || (usage.unreadableRollouts ?? 0) > 0 || hasRequestIssues ? .partial : .ready
        } else { state = .waiting }
        let safeName = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return DeviceSnapshot(id: id, date: now, usage: usage, hardware: hardwareIsCurrent ? hardware : nil, traffic: traffic,
                              name: String(String.UnicodeScalarView(safeName)).trimmingCharacters(in: .whitespacesAndNewlines),
                              deviceType: type, month: usage.map { $0.daily.reduce(0, +) },
                              availableDiskBytes: diskFree, sampledAt: hardwareIsCurrent ? sampledAt : nil,
                              collecting: collecting, codexCollection: state)
    }

    func restoreBenchmarks() {
        restoreNetwork()
        restoreCodex()
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        historyExpiry?.cancel()
        let dates = history.map(\.date) + codexHistory.map(\.date) + failedCodexAttempts
        guard let earliest = dates.min() else { return }
        let delay = max(1, earliest.addingTimeInterval(retention).timeIntervalSinceNow + 1)
        historyExpiry = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                self?.restoreBenchmarks()
            } catch { }
        }
    }

    func restoreNetwork() {
        do {
            let url = try LocalStore.directory().appendingPathComponent("benchmarks.json")
            let previous = try LocalStore.load([NetworkResult].self, from: url) ?? []
            history = NetworkResult.retained(previous)
            network = history.last
            networkIssues = network?.issues ?? []
            if previous.count != history.count { try LocalStore.save(history, to: url) }
        } catch { networkError = true }
    }
    func speedTest() async {
        guard !networkRunning, !codexRunning else { return }; networkRunning = true; networkError = false; defer { networkRunning = false }
        let previousIssues = networkIssues
        networkIssues = []
        let job = Task { try await Collectors.network() }
        networkTask = job
        defer { networkTask = nil }
        let result: NetworkResult
        do { result = try await job.value }
        catch is CancellationError { networkIssues = previousIssues; return }
        catch NetworkBenchmarkError.noMeasurements(let issues) {
            networkIssues = issues
            networkError = true
            return
        } catch { networkError = true; return }
        networkIssues = result.issues ?? []
        history = NetworkResult.retained(history + [result]); network = result
        scheduleExpiry()
        do { try LocalStore.save(history, to: LocalStore.directory().appendingPathComponent("benchmarks.json")) } catch { networkError = true }
    }
    func cancelNetwork() { networkTask?.cancel() }

    func refreshQuotaIfNeeded() async {
        if let lastQuotaAttempt, lastQuotaAttempt.duration(to: .now) < .seconds(60) { return }
        await refreshQuota()
    }

    func refreshQuota() async {
        guard !Task.isCancelled, !quotaBusy, !codexRunning, !codexChecking, !codexSigningIn else { return }
        lastQuotaAttempt = .now
        quotaBusy = true
        quotaError = false
        let job = Task { try await CodexQuota().readQuotaCancellable() }
        codexQuotaTask = job
        defer {
            codexQuotaTask = nil
            quotaBusy = false
        }
        do {
            quota = try await job.value
            codexSignedIn = true
        } catch is CancellationError {
            return
        } catch CodexBenchmarkError.subscriptionRequired {
            quota = nil
            quotaError = true
            codexSignedIn = false
        } catch {
            quotaError = true
        }
    }

    func restoreCodex() {
        do {
            let file = try LocalStore.directory().appendingPathComponent("codex-benchmarks.json")
            let all = try LocalStore.load([CodexResult].self, from: file) ?? []
            let now = Date()
            codexHistory = all.filter { $0.date >= now.addingTimeInterval(-retention) && $0.date <= now }
            codex = codexHistory.last
            let failuresURL = try LocalStore.directory().appendingPathComponent("codex-benchmark-failures.json")
            let failures = try LocalStore.load([Date].self, from: failuresURL) ?? []
            failedCodexAttempts = failures.filter { $0 >= now.addingTimeInterval(-retention) && $0 <= now }
            if failedCodexAttempts != failures { try LocalStore.save(failedCodexAttempts, to: failuresURL) }
            if codexHistory.count != all.count { try LocalStore.save(codexHistory, to: file) }
        } catch {
            codexError = String(localized: "Could not load test history")
        }
    }

    func refreshCodexAccount() async {
        guard !codexChecking, !codexSigningIn, !codexRunning, !quotaBusy else { return }
        codexChecking = true
        let job = Task { try await CodexBenchmark.checkAccountCancellable() }
        codexAccountTask = job
        defer {
            codexAccountTask = nil
            codexChecking = false
        }
        do {
            codexSignedIn = try await job.value
        } catch is CancellationError {
            return
        } catch {
            codexSignedIn = false
            codexLoginError = codexLoginMessage(error)
        }
    }

    func signInToCodex() {
        guard codexLogin == nil, !codexChecking, !codexRunning, !quotaBusy else { return }
        codexSigningIn = true
        quota = nil
        quotaError = false
        lastQuotaAttempt = nil
        codexLoginError = nil
        codexError = nil
        codexLogin = Task { [weak self] in
            defer {
                self?.codexLogin = nil
                self?.codexDeviceCode = nil
                self?.codexSigningIn = false
            }
            do {
                try await CodexBenchmark.signIn { [weak self] code in
                    guard !Task.isCancelled else { return }
                    self?.codexDeviceCode = code
                }
                self?.codexSignedIn = true
            } catch {
                if !Task.isCancelled { self?.codexLoginError = self?.codexLoginMessage(error) }
            }
        }
    }

    func cancelCodexLogin() {
        codexLogin?.cancel()
        codexDeviceCode = nil
    }

    private func codexLoginMessage(_ error: Error) -> String {
        switch error {
        case CodexBenchmarkError.cliUnavailable: return String(localized: "Install the official Codex CLI or the ChatGPT app.")
        case CodexBenchmarkError.unsafeConfiguration: return String(localized: "The sign-in isolation check failed.")
        default: return String(localized: "Sign-in failed. Check your connection and ChatGPT device authorization.")
        }
    }

    private var latestCodexAttempt: Date? {
        [lastAutomaticCodexAttempt, failedCodexAttempts.last].compactMap { $0 }.max()
    }

    func refreshAutomaticCodexSample() async -> TimeInterval {
        let interval = CodexBenchmark.automaticInterval
        guard !Task.isCancelled, automaticCodexTests else { return interval }
        let delay = CodexBenchmark.automaticDelay(now: Date(), latestSample: codex?.date, lastAttempt: latestCodexAttempt)
        if delay > 0 { return delay }
        if codexRunning || networkRunning || codexChecking || codexSigningIn || quotaBusy { return 60 }
        await refreshQuotaIfNeeded()
        if quotaBusy { return 60 }
        await benchmarkCodex(automatically: true)
        return interval
    }

    func benchmarkCodex(automatically: Bool = false) async {
        guard !Task.isCancelled, codexSignedIn, !codexRunning, !networkRunning,
              !codexChecking, !codexSigningIn, !quotaBusy else { return }
        if automatically {
            let now = Date()
            guard automaticCodexTests, !quotaError,
                  CodexBenchmark.shouldRunAutomatically(now: now, latestSample: codex?.date,
                                                        lastAttempt: latestCodexAttempt, quota: quota) else { return }
            lastAutomaticCodexAttempt = now
            UserDefaults.standard.set(now, forKey: "lastAutomaticCodexAttempt")
        }
        codexRunningAutomatically = automatically
        codexRunning = true
        codexError = nil
        let job = Task { try await CodexBenchmark.runCancellable() }
        codexBenchmarkTask = job
        defer {
            codexBenchmarkTask = nil
            codexRunningAutomatically = false
            codexRunning = false
        }
        do {
            let result = try await job.value
            restoreCodex()
            codexHistory.append(result)
            codex = result
            scheduleExpiry()
            try LocalStore.save(codexHistory, to: LocalStore.directory().appendingPathComponent("codex-benchmarks.json"))
        } catch is CancellationError {
            return
        } catch CodexBenchmarkError.cliUnavailable {
            codexError = String(localized: "Codex CLI unavailable")
        } catch CodexBenchmarkError.subscriptionRequired {
            codexSignedIn = false
            codexError = String(localized: "The subscription authorization expired. Sign in again.")
        } catch CodexBenchmarkError.unsafeConfiguration {
            codexError = String(localized: "The test isolation check failed")
        } catch {
            codexError = String(localized: "Test failed. Check connectivity and subscription limits.")
            failedCodexAttempts.append(Date())
            scheduleExpiry()
            if let directory = try? LocalStore.directory() {
                try? LocalStore.save(failedCodexAttempts, to: directory.appendingPathComponent("codex-benchmark-failures.json"))
            }
        }
    }

    func stopCodexWork() {
        cancelCodexLogin()
        codexAccountTask?.cancel()
        codexBenchmarkTask?.cancel()
        codexQuotaTask?.cancel()
    }

    func cancelAutomaticCodexTest() {
        if codexRunningAutomatically { codexBenchmarkTask?.cancel() }
    }

    func clearUsage() async throws {
        guard !clearingUsage else { return }
        clearingUsage = true
        defer { clearingUsage = false }
        usageImportEnabled = false
        while usageBusy { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.detached(priority: .utility) { try LocalStore.clearUsage() }.value
        usage = nil
        usageDay = nil
        lastFullUsageScan = nil
        lastUsageRefresh = nil
        usageUpdated = Date()
        usageError = false
        await group.exchange(self)
    }

    func setUsageActive(_ active: Bool) {
        guard usageActive != active else { return }
        usageActive = active
        if !active {
            rolloutWatch = nil
            lastUsageAttempt = nil
            usageImportTask?.cancel()
        }
    }

    func refreshUsage() async {
        guard usageActive, usageImportEnabled, !clearingUsage, !usageBusy else { return }
        let now = ContinuousClock.now
        let day = Ledger.day(Date())
        if let lastUsageAttempt, lastUsageAttempt.duration(to: now) < .seconds(20) { return }

        if rolloutWatch?.checkpoint.rootChanged == true {
            rolloutWatch = nil
        }
        if rolloutWatch == nil {
            let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
            rolloutWatch = RolloutWatch(codexRoot: root)
        }
        let watch = rolloutWatch
        let checkpoint = watch?.checkpoint
        let fullDue = lastFullUsageScan.map { $0.duration(to: now) >= .seconds(300) } ?? true
        let fullScan = fullDue || usageError || usageDay != day || checkpoint?.requiresFullScan != false
        let changed = checkpoint?.relativePaths ?? []
        if !fullScan, changed.isEmpty {
            lastUsageRefresh = now
            return
        }

        guard let binary = Bundle.main.executableURL?.path else { usageError = true; return }
        usageBusy = true
        lastUsageAttempt = now
        let job = Task {
            if fullScan {
                let data = try await ProcessRunner.runCancellable(binary, ["--import-usage"], timeout: 240)
                return try JSONDecoder().decode(UsageSummary.self, from: data)
            }
            let input = try JSONEncoder().encode(changed)
            let data = try await ProcessRunner.runCancellable(binary, ["--import-usage-delta"], timeout: 240, input: input)
            let result = try JSONDecoder().decode(RolloutDeltaRefresh.self, from: data)
            guard !result.outcome.requiresFullScan, let summary = result.summary else {
                throw CocoaError(.fileReadUnknown)
            }
            return summary
        }
        usageImportTask = job
        defer {
            usageImportTask = nil
            usageBusy = false
        }
        do {
            let result = try await job.value
            guard usageActive, usageImportEnabled else { return }
            usage = result
            let completed = result.refreshedAt ?? Date()
            usageDay = Ledger.day(completed)
            if (result.unreadableRollouts ?? 0) == 0 {
                if let checkpoint { watch?.acknowledge(checkpoint, fullScan: fullScan) }
                if fullScan { lastFullUsageScan = now }
            } else {
                // A partial result triggers a full retry, even on a quiet stream.
                lastFullUsageScan = nil
            }
            lastUsageRefresh = .now
            usageUpdated = completed
            usageError = false
        } catch is CancellationError {
            return
        } catch {
            usageError = true
        }
    }

}

struct Panel: View {
    static let width: CGFloat = 356

    @ObservedObject var model: Model
    var dashboard: () -> Void
    var codexDetails: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            header
            codex
            system
            traffic
        }
        .padding(16)
        .frame(width: Self.width)
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "waveform.path.ecg")
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            Text("Mac Monitor").font(.headline)
            Spacer(minLength: 6)
            Button(action: dashboard) {
                Label("Dashboard", systemImage: "rectangle.split.2x1")
            }
            .controlSize(.small)
            Button { NSApp.terminate(nil) } label: {
                Image(systemName: "power").frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Quit Mac Monitor")
            .help("Quit Mac Monitor")
        }
    }

    private var system: some View {
        let hardware = model.hardware
        let memory = hardware?.memory
        let memoryRatio = memory.flatMap { reading -> Double? in
            guard let used = reading.ram_usage, let total = reading.ram_total, total > 0 else { return nil }
            return used / total
        }
        return VStack(alignment: .leading, spacing: 8) {
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    metric("CPU", icon: "cpu", value: SystemReadings.ratio(hardware?.cpu_active_ratio),
                           level: hardware?.cpu_active_ratio, status: model.cpuLoad.status)
                    metric("GPU", icon: "square.stack.3d.up", value: SystemReadings.ratio(hardware?.gpu_active_ratio),
                           level: hardware?.gpu_active_ratio, status: model.gpuLoad.status)
                }
                GridRow {
                    metric("Memory", icon: "memorychip", value: SystemReadings.memoryValue(used: memory?.ram_usage, total: memory?.ram_total),
                           level: memoryRatio, status: .memory(pressure: memory?.pressure_level))
                    metric("Disk available", icon: "internaldrive", value: model.availableDisk,
                           level: model.diskFreePercent, status: .disk(free: model.diskFreePercent))
                        .help(model.disk)
                }
            }
            if let temperature = hardware?.temp?.cpu_temp_avg {
                LabeledContent("CPU temperature", value: temperature.formatted(.number.precision(.fractionLength(1))) + " °C")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HardwareNotices(model: model)
        }
    }

    private func metric(_ title: LocalizedStringKey, icon: String, value: String, level: Double?,
                        status: HardwareStatus) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HardwareReadingTitle(title: title, icon: icon, status: status)
            Text(value)
                .font(.system(size: 16, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            HardwareReadingBar(level: level, status: status)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private var traffic: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Live traffic").font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 12) {
                rate("Download", icon: "arrow.down", bytes: model.traffic?.downloadBytesPerSecond)
                Divider().frame(height: 22)
                rate("Upload", icon: "arrow.up", bytes: model.traffic?.uploadBytesPerSecond)
            }
        }
    }

    private func rate(_ title: LocalizedStringKey, icon: String, bytes: Double?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(bytes.map(TrafficReadings.rate) ?? "—")
                .font(.subheadline.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var codex: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Codex", systemImage: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("AI Details", action: codexDetails)
                    .controlSize(.mini)
            }
            HStack {
                Text("Today’s Token")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                TimelineView(.everyMinute) { _ in
                    TokenCountText(value: model.currentUsage?.localTokenTotal(on: Date()))
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            Divider()
            HStack(alignment: .top, spacing: 12) {
                speedSummary
                    .frame(maxWidth: .infinity, alignment: .leading)
                quotaSummary
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !model.usageImportEnabled {
                Text("Local log import paused").font(.caption).foregroundStyle(.secondary)
            } else if model.usageError {
                Label("Local usage refresh failed", systemImage: "exclamationmark.circle").font(.caption)
            } else if model.usageBusy && model.currentUsage == nil {
                Text("Updating local usage…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(11)
        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private var speedSummary: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label("Last AI speed test", systemImage: "bolt")
                .font(.caption).foregroundStyle(.secondary)
            if model.codexRunningAutomatically {
                Text("Testing automatically…").font(.caption).foregroundStyle(.secondary)
            } else if let sample = model.codex, sample.tokensPerSecond.isFinite, sample.tokensPerSecond >= 0 {
                Text(sample.tokensPerSecond.formatted(.number.precision(.fractionLength(1))) + " Token/s")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            } else {
                Text("No speed test yet").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var quotaSummary: some View {
        let windows = model.quota?.codexWindows(at: Date()) ?? []
        return VStack(alignment: .leading, spacing: 3) {
            Label("Remaining quota", systemImage: "gauge.with.dots.needle.33percent")
                .font(.caption).foregroundStyle(.secondary)
            if !windows.isEmpty {
                ForEach(windows) { window in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text((window.remaining / 100).formatted(.percent.precision(.fractionLength(0...1))))
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                        Text(quotaWindowDuration(window.windowDurationMins))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if model.quotaError {
                    Text("Last known").font(.caption2).foregroundStyle(.secondary)
                }
            } else if model.quotaBusy {
                Text("Checking…").font(.caption).foregroundStyle(.secondary)
            } else {
                Button(action: codexDetails) {
                    Text(model.quotaError ? "Check in AI Performance" : "View quota details")
                        .font(.caption)
                }
                .buttonStyle(.link)
            }
        }
    }

}

@MainActor final class MenuController: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model = Model()
    private var panel: NSPopover?
    private var panelHeightLimit: CGFloat?
    private var panelLocalEvents: Any?
    private var panelGlobalClicks: Any?
    private var usageRefresh: Task<Void, Never>?
    private var sampling: Task<Void, Never>?
    private var localMetrics: Task<Void, Never>?
    private var automaticCodexSchedule: Task<Void, Never>?
    private var statusMenuMonitor: Any?
    private var dashboardWindow: NSWindow?
    private var dashboardRequested = false
    private var isSuspended = false
    private var wakeCheck: Task<Void, Never>?
    private var configuredInterval: Int?
    private var preferences: Set<AnyCancellable> = []
    private lazy var alerts = MonitorAlerts(model: model)

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = item.button else { return }
        button.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Mac Monitor")
        button.image?.isTemplate = true
        button.toolTip = "Mac Monitor"
        button.target = self
        button.action = #selector(togglePanel)
        statusMenuMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self, weak button] event in
            guard let self, let button, let window = button.window,
                  event.window === window,
                  event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                  button.bounds.contains(button.convert(event.locationInWindow, from: nil)) else { return event }
            self.showStatusMenu(event, for: button)
            return nil
        }
        model.restoreBenchmarks()
        model.$automaticCodexTests
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in self?.updateAutomaticCodexSchedule(enabled: enabled) }
            .store(in: &preferences)
        updateCollectors()
        model.group.start(model)
        alerts.start()
        model.$foregroundInterval.combineLatest(model.$backgroundInterval, model.$backgroundSampling)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateCollectors() }
            .store(in: &preferences)
        button.imagePosition = .imageLeading
        button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize(for: .small), weight: .regular)
        model.$menuMetric.combineLatest(model.$hardware, model.$traffic)
            .map { Self.statusTitle(metric: $0, hardware: $1, traffic: $2) }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak button] title in button?.title = title }
            .store(in: &preferences)
        model.group.$folder.combineLatest(model.$usageImportEnabled)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateCollectors() }
            .store(in: &preferences)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(suspendPanel(_:)),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(suspendPanel(_:)),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(suspendPanel(_:)),
                              name: NSWorkspace.willSleepNotification, object: nil)
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(resumeCollection(_:)), name: name, object: nil)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        resumeCollection(notification)
    }

    func applicationDidResignActive(_ notification: Notification) {
        panel?.close()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopPanelDismissal()
        wakeCheck?.cancel()
        if let statusMenuMonitor { NSEvent.removeMonitor(statusMenuMonitor) }
        usageRefresh?.cancel()
        usageRefresh = nil
        localMetrics?.cancel()
        automaticCodexSchedule?.cancel()
        localMetrics = nil
        sampling?.cancel()
        model.setUsageActive(false)
        model.group.stop()
        model.cancelNetwork()
        model.stopCodexWork()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func showStatusMenu(_ event: NSEvent, for button: NSStatusBarButton) {
        panel?.close()
        let menu = NSMenu()
        let dashboard = NSMenuItem(title: String(localized: "Open Dashboard"), action: #selector(openDashboard), keyEquivalent: "")
        dashboard.target = self
        menu.addItem(dashboard)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: String(localized: "Quit Mac Monitor"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.addItem(quit)
        NSMenu.popUpContextMenu(menu, with: event, for: button)
    }

    private static func statusTitle(metric: String, hardware: Hardware?, traffic: Traffic?) -> String {
        switch metric {
        case "cpu": return hardware?.cpu_active_ratio.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—"
        case "memory":
            guard let usage = hardware?.memory?.ram_usage, let total = hardware?.memory?.ram_total, total > 0 else { return "—" }
            return (usage / total).formatted(.percent.precision(.fractionLength(0)))
        case "network":
            return traffic.map { "↓ " + ($0.downloadBytesPerSecond / 1024).formatted(.number.precision(.fractionLength(0))) + " KiB/s" } ?? "—"
        default: return ""
        }
    }

    @objc private func suspendPanel(_ notification: Notification) {
        wakeCheck?.cancel()
        wakeCheck = nil
        isSuspended = true
        updateAutomaticCodexSchedule(enabled: model.automaticCodexTests)
        panel?.close()
        model.group.suspend(true, model: model)
        updateCollectors()
    }

    @objc private func resumeCollection(_ notification: Notification) {
        guard isSuspended, !resumeWhenDisplayIsReady(), wakeCheck == nil else { return }
        // A full wake can arrive before WindowServer has turned the display on.
        wakeCheck = Task { [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                if self.resumeWhenDisplayIsReady() { return }
            }
            self?.wakeCheck = nil
        }
    }

    private func resumeWhenDisplayIsReady() -> Bool {
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return false }
        wakeCheck?.cancel()
        wakeCheck = nil
        isSuspended = false
        updateAutomaticCodexSchedule(enabled: model.automaticCodexTests)
        model.group.suspend(false, model: model)
        if dashboardRequested, dashboardWindow?.isVisible != true, dashboardWindow?.isMiniaturized != true {
            // Restore a system-dismissed Dashboard without taking keyboard focus.
            dashboard().orderFrontRegardless()
        }
        updateCollectors()
        return true
    }

    @objc private func openDashboard() {
        dashboardRequested = true
        NSApp.activate(ignoringOtherApps: true)
        dashboard().makeKeyAndOrderFront(nil)
        panel?.close()
        updateCollectors()
    }

    private func dashboard() -> NSWindow {
        if let dashboardWindow { return dashboardWindow }
        let host = NSHostingController(rootView: Dashboard(model: model, group: model.group))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.contentViewController = host
        window.setContentSize(NSSize(width: 920, height: 660))
        window.minSize = NSSize(width: 695, height: 490)
        window.title = "Mac Monitor"
        window.isReleasedWhenClosed = false
        window.delegate = self
        if !window.setFrameUsingName("MacMonitorDashboard") { window.center() }
        window.setFrameAutosaveName("MacMonitorDashboard")
        dashboardWindow = window
        return window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === dashboardWindow { dashboardRequested = false }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === dashboardWindow {
            dashboardWindow = nil
        }
        updateCollectors()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if !isSuspended { dashboardRequested = false }
        updateCollectors()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        dashboardRequested = true
        updateCollectors()
    }

    private func updateCollectors() {
        let foreground = panel?.isShown == true || dashboardWindow.map { $0.isVisible && !$0.isMiniaturized } == true
        let usageEnabled = !isSuspended && model.usageImportEnabled
        model.setUsageActive(usageEnabled && (foreground || model.group.folder != nil))
        if usageEnabled && foreground {
            if usageRefresh == nil {
                usageRefresh = Task { [weak self] in
                    while !Task.isCancelled {
                        await self?.model.refreshUsage()
                        try? await Task.sleep(for: .seconds(30))
                    }
                }
            }
        } else {
            usageRefresh?.cancel()
            usageRefresh = nil
        }

        let interval: Int? = isSuspended ? nil : (foreground ? min(10, max(1, model.foregroundInterval)) :
                           (model.backgroundSampling ? min(120, max(15, model.backgroundInterval)) : nil))
        guard interval != configuredInterval else { return }
        configuredInterval = interval
        sampling?.cancel()
        localMetrics?.cancel()
        sampling = nil
        localMetrics = nil
        model.stopSampling()
        model.collecting = interval != nil
        guard let interval else { return }
        sampling = Task { [weak model] in await model?.sampleHardware(interval: interval) }
        localMetrics = Task { [weak model] in
            while !Task.isCancelled {
                model?.refreshLocalMetrics()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func updateAutomaticCodexSchedule(enabled: Bool) {
        guard enabled, !isSuspended else {
            automaticCodexSchedule?.cancel()
            automaticCodexSchedule = nil
            model.cancelAutomaticCodexTest()
            return
        }
        guard automaticCodexSchedule == nil else { return }
        automaticCodexSchedule = Task { [weak model] in
            while !Task.isCancelled, let model {
                let delay = await model.refreshAutomaticCodexSample()
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    @objc private func togglePanel() {
        if let panel, panel.isShown {
            panel.performClose(nil)
            return
        }
        guard let button = item.button, CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }
        let panel = self.panel ?? NSPopover()
        panel.behavior = .transient
        panel.delegate = self
        let limit = max(300, (button.window?.screen?.visibleFrame.height ?? 800) - 40)
        if panelHeightLimit != limit {
            // Reuse the SwiftUI host when reopening the status popover on the same display.
            let dashboard: () -> Void = { [weak self] in self?.openDashboard() }
            let codexDetails: () -> Void = { [weak self] in
                self?.model.dashboardPage = .performance
                self?.openDashboard()
            }
            let host = NSHostingController(rootView: ViewThatFits(in: .vertical) {
                Panel(model: model, dashboard: dashboard, codexDetails: codexDetails)
                ScrollView { Panel(model: model, dashboard: dashboard, codexDetails: codexDetails) }.frame(height: limit)
            }.frame(width: Panel.width).frame(maxHeight: limit))
            host.sizingOptions = [.preferredContentSize]
            panel.contentViewController = host
            panel.contentSize = host.view.fittingSize
            panelHeightLimit = limit
        }
        self.panel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if panel.isShown { startPanelDismissal(panel, anchor: button) }
        updateCollectors()
        Task { [weak model] in await model?.refreshQuotaIfNeeded() }
    }

    private func startPanelDismissal(_ panel: NSPopover, anchor: NSStatusBarButton) {
        stopPanelDismissal()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        panelLocalEvents = NSEvent.addLocalMonitorForEvents(matching: [clicks, .keyDown]) { [weak panel, weak anchor] event in
            guard let panel, panel.isShown else { return event }
            if event.type == .keyDown {
                guard event.keyCode == 53 else { return event }
                panel.close()
                return nil
            }
            if let anchor, let window = anchor.window, event.window === window,
               anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) {
                return event
            }
            if let contentWindow = panel.contentViewController?.view.window {
                var clickedWindow = event.window
                while let window = clickedWindow {
                    if window === contentWindow { return event }
                    clickedWindow = window.parent
                }
            }
            panel.close()
            return event
        }
        // Cross-application clicks don't pass through this application's local event monitor.
        panelGlobalClicks = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak panel] _ in
            if panel?.isShown == true { panel?.close() }
        }
    }

    private func stopPanelDismissal() {
        if let panelLocalEvents { NSEvent.removeMonitor(panelLocalEvents) }
        if let panelGlobalClicks { NSEvent.removeMonitor(panelGlobalClicks) }
        panelLocalEvents = nil
        panelGlobalClicks = nil
    }

    func popoverDidClose(_ notification: Notification) {
        guard panel?.isShown != true else { return }
        stopPanelDismissal()
        updateCollectors()
    }

}

@main struct MacMonitorApp {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--check-codex-quota"]) {
            do {
                let quota = try CodexQuota().readQuota()
                print("Codex App Server returned \(quota.buckets.count) quota buckets.")
            } catch CodexBenchmarkError.cliUnavailable {
                print("Official Codex CLI unavailable."); exit(EXIT_FAILURE)
            } catch CodexBenchmarkError.subscriptionRequired {
                print("Mac Monitor requires its own ChatGPT sign-in."); exit(EXIT_FAILURE)
            } catch CodexBenchmarkError.unsafeConfiguration {
                print("Codex profile isolation check failed."); exit(EXIT_FAILURE)
            } catch {
                print("Codex App Server quota query failed."); exit(EXIT_FAILURE)
            }
            return
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--import-usage"]) {
            do {
                let summary = try LocalStore.refreshUsage()
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(summary))
            } catch {
                exit(EXIT_FAILURE)
            }
            return
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--import-usage-delta"]) {
            do {
                // At most 512 paths, each at most 1023 UTF-8 bytes on macOS.
                let maximumInputBytes = 2 * 1024 * 1024
                var input = Data()
                while let chunk = try FileHandle.standardInput.read(upToCount: 32 * 1024), !chunk.isEmpty {
                    guard input.count + chunk.count <= maximumInputBytes else {
                        throw CocoaError(.fileReadTooLarge)
                    }
                    input.append(chunk)
                }
                let paths = try JSONDecoder().decode([String].self, from: input)
                let result = try LocalStore.refreshUsage(changedRollouts: paths)
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(result))
            } catch {
                exit(EXIT_FAILURE)
            }
            return
        }
        let app = NSApplication.shared
        let controller = MenuController()
        app.setActivationPolicy(.accessory)
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}
#else
@main struct MacMonitorApp { static func main() { print("The menu bar app requires macOS 14+.") } }
#endif
