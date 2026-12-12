#if os(macOS)
import SwiftUI
import AppKit
import Darwin
import MonitorCore

@MainActor final class Model: ObservableObject {
    let group = DeviceGroup()
    private var usageDay: String?
    var currentUsage: UsageSummary? {
        guard !usageError, usageDay == Ledger.day(Date()), let lastUsageRefresh,
              lastUsageRefresh.duration(to: .now) < .seconds(90) else { return nil }
        return usage
    }
    @Published var hardware: Hardware?
    @Published var traffic: Traffic?
    private var trafficSampler = TrafficSampler()
    @Published var disk: String = "—"
    @Published var thermal: String = ""
    @Published var network: NetworkResult?
    @Published var networkRunning = false
    @Published var networkError = false
    @Published var codex: CodexResult?
    @Published var codexRunning = false
    @Published var codexError: String?
    @Published private(set) var codexSignedIn = false
    @Published private(set) var codexChecking = false
    @Published private(set) var codexSigningIn = false
    @Published private(set) var codexDeviceCode: CodexDeviceCode?
    @Published private(set) var codexLoginError: String?
    private var codexLogin: Task<Void, Never>?
    private var codexHistory: [CodexResult] = []
    @Published var usage: UsageSummary?
    @Published var usageBusy = false
    @Published var usageError = false
    @Published var hardwareError = false
    private var history: [NetworkResult] = []
    private var historyExpiry: Task<Void, Never>?
    private let retention: TimeInterval = 7 * 86_400
    private var lastUsageRefresh: ContinuousClock.Instant?
    func stopSampling() {
        trafficSampler = TrafficSampler()
        traffic = nil
        hardware = nil
        disk = "—"
        thermal = ""
    }

    func sampleHardware() async {
        while !Task.isCancelled {
            do {
                for try await sample in Collectors.hardwareStream() {
                    guard !Task.isCancelled else { return }
                    hardware = sample
                    hardwareError = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                hardware = nil
                hardwareError = true
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func refreshLocalMetrics() {
        traffic = trafficSampler.sample()
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let r = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]), let available = r.volumeAvailableCapacity, let total = r.volumeTotalCapacity {
            disk = String(format: "%.0f GB 可用 / %.0f GB", Double(available)/1e9, Double(total)/1e9)
        }
        switch ProcessInfo.processInfo.thermalState { case .fair: thermal = "热压力轻度升高"; case .serious: thermal = "热压力较高"; case .critical: thermal = "热压力严重"; default: thermal = "" }
    }
    func restoreBenchmarks() {
        restoreNetwork()
        restoreCodex()
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        historyExpiry?.cancel()
        let dates = history.map(\.date) + codexHistory.map(\.date)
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
            history = NetworkResult.retained(previous); network = history.last
            if previous.count != history.count { try LocalStore.save(history, to: url) }
        } catch { networkError = true }
    }
    func speedTest() async {
        guard !networkRunning, !codexRunning else { return }; networkRunning = true; networkError = false; defer { networkRunning = false }
        let result = try? await Collectors.network()
        guard let result else { networkError = true; return }
        history = NetworkResult.retained(history + [result]); network = result
        scheduleExpiry()
        do { try LocalStore.save(history, to: LocalStore.directory().appendingPathComponent("benchmarks.json")) } catch { networkError = true }
    }
    func restoreCodex() {
        do {
            let file = try LocalStore.directory().appendingPathComponent("codex-benchmarks.json")
            let all = try LocalStore.load([CodexResult].self, from: file) ?? []
            let now = Date()
            codexHistory = all.filter { $0.date >= now.addingTimeInterval(-retention) && $0.date <= now }
            codex = codexHistory.last
            if codexHistory.count != all.count { try LocalStore.save(codexHistory, to: file) }
        } catch {
            codexError = "测速历史读取失败"
        }
    }

    func refreshCodexAccount() async {
        guard !codexChecking, !codexSigningIn, !codexRunning else { return }
        codexChecking = true
        defer { codexChecking = false }
        do {
            codexSignedIn = try await Task.detached(priority: .utility) { try CodexBenchmark.isSignedIn() }.value
        } catch {
            codexSignedIn = false
            codexLoginError = codexLoginMessage(error)
        }
    }

    func signInToCodex() {
        guard codexLogin == nil, !codexChecking, !codexRunning else { return }
        codexSigningIn = true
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
        case CodexBenchmarkError.cliUnavailable: return "请安装 ChatGPT 桌面版，然后重新打开面板。"
        case CodexBenchmarkError.unsafeConfiguration: return "登录配置未通过隔离检查。"
        default: return "登录未完成。请检查网络和 ChatGPT 的设备授权设置，再试一次。"
        }
    }

    func benchmarkCodex() async {
        guard codexSignedIn, !codexRunning, !networkRunning, !codexSigningIn else { return }
        codexRunning = true
        codexError = nil
        defer { codexRunning = false }
        do {
            let result = try await Task.detached(priority: .utility) { try CodexBenchmark.run() }.value
            restoreCodex()
            codexHistory.append(result)
            codex = result
            scheduleExpiry()
            try LocalStore.save(codexHistory, to: LocalStore.directory().appendingPathComponent("codex-benchmarks.json"))
        } catch CodexBenchmarkError.cliUnavailable {
            codexError = "未找到 Codex CLI"
        } catch CodexBenchmarkError.subscriptionRequired {
            codexSignedIn = false
            codexError = "订阅授权已失效，请重新登录。"
        } catch CodexBenchmarkError.unsafeConfiguration {
            codexError = "测速配置未通过隔离检查"
        } catch {
            codexError = "测速未完成，请检查连接和订阅额度"
        }
    }

    func refreshUsage() async {
        if let lastUsageRefresh, lastUsageRefresh.duration(to: .now) < .seconds(30) { return }
        guard !usageBusy else { return }; usageBusy = true; usageError = false; defer { usageBusy = false }
        let result = await Task.detached(priority: .utility) { () -> UsageSummary? in
            guard let binary = Bundle.main.executableURL?.path,
                  let data = try? ProcessRunner.run(binary, ["--import-usage"], timeout: 240) else { return nil }
            return try? JSONDecoder().decode(UsageSummary.self, from: data)
        }.value
        if let result {
            usage = result
            usageDay = Ledger.day(Date())
            lastUsageRefresh = .now
        } else {
            usageError = true
        }
    }
}

struct Panel: View {
    @ObservedObject var model: Model
    @AppStorage("usageScope") private var scope = 0
    @AppStorage("usageExpanded") private var expanded = false
    @State private var copiedDeviceCode = false
    private func number(_ value: Double?, _ unit: String = "", digits: Int = 0) -> String { guard let value, value.isFinite else { return "—" }; return String(format: "%.*f", digits, value) + unit }
    private func tokens(_ n: Int64) -> String { n >= 1_000_000 ? String(format: "%.2fM", Double(n)/1e6) : n >= 1000 ? String(format: "%.1fK", Double(n)/1000) : String(n) }
    private var totals: Usage? {
        guard let usage = model.usage else { return nil }
        switch scope { case 0: return usage.today; case 1: return usage.week; default: return usage.all }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Mac Monitor").font(.headline)
                Spacer()
                Button {
                    NSApp.terminate(nil)
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("退出 Mac Monitor")
                .help("退出 Mac Monitor")
            }
            Divider()
            Text("系统").font(.headline)
            metric("CPU", model.hardware?.cpu_active_ratio.map { $0 * 100 }, suffix: "%")
            metric("GPU", model.hardware?.gpu_active_ratio.map { $0 * 100 }, suffix: "%")
            let mem = model.hardware?.memory
            line("内存", "\(number(mem?.ram_usage.map { $0 / 1_073_741_824 }, digits: 1)) / \(number(mem?.ram_total.map { $0 / 1_073_741_824 }, " GiB", digits: 1))")
            line("磁盘", model.disk)
            line("CPU 温度", number(model.hardware?.temp?.cpu_temp_avg, " °C", digits: 1))
            if let p = mem?.pressure_level, p >= 2 { Text("内存压力较高").font(.caption).foregroundStyle(.orange) }
            if !model.thermal.isEmpty { Text(model.thermal).font(.caption).foregroundStyle(.orange) }
            if model.hardwareError { Text("硬件采集不可用：请安装 macmon 或检查兼容性").font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack { Text("网络").font(.headline); Spacer(); Button(model.networkRunning ? "测速中…" : "测速") { Task { await model.speedTest() } }.disabled(model.networkRunning || model.codexRunning).help("向 Cloudflare 测速端点收发合成数据") }
            HStack(alignment: .top, spacing: 8) {
                value("下载", number(model.network?.downloadMbps, " Mbps", digits: 1))
                value("上传", number(model.network?.uploadMbps, " Mbps", digits: 1))
                value("空闲延迟", number(model.network?.idleMs, " ms"), trailing: true)
            }
            if let date = model.network?.date { Text("上次测速：\(date.formatted(date: .abbreviated, time: .shortened))").font(.caption2).foregroundStyle(.secondary) }
            line("实时流量", "↓ \(number(model.traffic.map { $0.downloadBytesPerSecond / 1024 }, " KiB/s"))  ↑ \(number(model.traffic.map { $0.uploadBytesPerSecond / 1024 }, " KiB/s"))")
            if model.networkError { Text("测速或保存失败").font(.caption).foregroundStyle(.orange) }
            else if let result = model.network, result.downloadMbps == nil || result.uploadMbps == nil {
                Text("部分测速未完成").font(.caption).foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Text("Codex").font(.headline)
                Spacer()
                if model.codexSignedIn {
                    Text("已登录").font(.caption).foregroundStyle(.secondary)
                    Button(model.codexRunning ? "测速中…" : "测速") { Task { await model.benchmarkCodex() } }
                        .disabled(model.codexRunning || model.networkRunning)
                } else if model.codexSigningIn {
                    Button("取消登录") { model.cancelCodexLogin() }
                } else {
                    Button(model.codexChecking ? "正在检查…" : "登录 ChatGPT") { model.signInToCodex() }
                        .disabled(model.codexChecking)
                }
            }
            if let code = model.codexDeviceCode {
                VStack(alignment: .leading, spacing: 6) {
                    Text("在 OpenAI 页面输入设备码，完成后返回。").font(.caption)
                    HStack {
                        Text(code.userCode).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        Button(copiedDeviceCode ? "已复制" : "复制") {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            copiedDeviceCode = pasteboard.setString(code.userCode, forType: .string)
                        }
                        .accessibilityLabel(copiedDeviceCode ? "设备码已复制" : "复制设备码")
                        Spacer()
                        Link("打开授权页面", destination: code.verificationURL)
                    }
                }
            } else if model.codexSigningIn {
                Text("正在获取设备码…").font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.codexLoginError { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                value("估算生成速度", number(model.codex?.tokensPerSecond, " Token/s", digits: 1))
                value("首 Token 延迟", number(model.codex?.firstVisibleTokenMilliseconds, " ms"), trailing: true)
            }
            if let result = model.codex {
                Text("\(result.model ?? "未知模型") · \(number(result.durationSeconds, " s", digits: 1)) · \(result.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if let error = model.codexError { Text(error).font(.caption).foregroundStyle(.orange) }
            if model.codexSignedIn { QuotaView(model: model) }
            Picker("用量范围", selection: $scope) { Text("今日").tag(0); Text("7 天").tag(1); Text("累计").tag(2) }.pickerStyle(.segmented).labelsHidden()
            line("任务成功率", totals?.completionRate.map { String(format: "%.1f%%", $0*100) } ?? "—")
            if let u = totals, u.unknown > 0 { Text("\(u.unknown) 个结束事件状态不明，未计入成功率").font(.caption2).foregroundStyle(.secondary) }
            Button { expanded.toggle() } label: { HStack { Text("Token 消耗").foregroundStyle(.secondary); Spacer(); Text(totals.map { tokens($0.total) } ?? "—").monospacedDigit(); Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2) } }.buttonStyle(.plain)
            if expanded, let u = totals, let summary = model.usage {
                line("输入 / 其中缓存", "\(tokens(u.input)) / \(tokens(u.cached))")
                line("输出 / 其中推理", "\(tokens(u.output)) / \(tokens(u.reasoning))")
                line("缓存命中率", u.input > 0 ? number(100 * Double(u.cached) / Double(u.input), "%", digits: 1) : "—")
                UsageTrend(daily: summary.daily)
            }
            if model.usage?.restored == true {
                Text("已从本机备份恢复用量").font(.caption).foregroundStyle(.secondary)
            }
            if let count = model.usage?.conflicts, count > 0 {
                Text("\(count) 个日志已改写，无法确认会话，已暂停导入这些文件。").font(.caption).foregroundStyle(.orange)
            }
            if model.usageBusy { Text("正在读取本机用量…").font(.caption2).foregroundStyle(.secondary) }
            if model.usageError { Text("本机日志读取失败或不存在").font(.caption2).foregroundStyle(.orange) }
            Text("本机日志 · UTC 日界 · 部分覆盖").font(.caption2).foregroundStyle(.secondary)
            if let l = model.usage, l.skippedRecords > 0 { Text("已跳过 \(l.skippedRecords) 条不明确或不支持的记录").font(.caption2).foregroundStyle(.secondary) }
            Divider()
            DevicesView(group: model.group, model: model)
        }.padding(14).frame(width: 350)
            .onChange(of: model.codexDeviceCode?.userCode) {
                copiedDeviceCode = false
            }
    }
    func line(_ name: String, _ value: String) -> some View { HStack { Text(name).foregroundStyle(.secondary); Spacer(); Text(value).monospacedDigit() }.font(.subheadline) }
    func value(_ name: String, _ value: String, trailing: Bool = false) -> some View {
        VStack(alignment: trailing ? .trailing : .leading, spacing: 3) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
    }
    func metric(_ name: String, _ v: Double?, suffix: String) -> some View { HStack { Text(name).foregroundStyle(.secondary).frame(width: 36, alignment: .leading); ProgressView(value: min(100,max(0,v ?? 0)), total: 100).progressViewStyle(.linear).opacity(v == nil ? 0.25 : 1); Text(number(v, suffix)).monospacedDigit().frame(width: 48, alignment: .trailing) }.font(.subheadline) }
}
@MainActor final class MenuController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let model = Model()
    private var panel: NSPopover?
    private var usageRefresh: Task<Void, Never>?
    private var sampling: Task<Void, Never>?
    private var localMetrics: Task<Void, Never>?
    private var statusMenuMonitor: Any?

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
        model.group.start(model)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(suspendPanel(_:)),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(suspendPanel(_:)),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let statusMenuMonitor { NSEvent.removeMonitor(statusMenuMonitor) }
        usageRefresh?.cancel()
        usageRefresh = nil
        localMetrics?.cancel()
        localMetrics = nil
        sampling?.cancel()
        model.cancelCodexLogin()
    }

    private func showStatusMenu(_ event: NSEvent, for button: NSStatusBarButton) {
        panel?.close()
        let menu = NSMenu()
        let quit = NSMenuItem(title: "退出 Mac Monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.addItem(quit)
        NSMenu.popUpContextMenu(menu, with: event, for: button)
    }

    @objc private func suspendPanel(_ notification: Notification) {
        panel?.close()
    }

    @objc private func togglePanel() {
        if let panel {
            panel.performClose(nil)
            return
        }
        guard let button = item.button, CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }
        let panel = NSPopover()
        panel.behavior = .transient
        panel.delegate = self
        let limit = max(300, (button.window?.screen?.visibleFrame.height ?? 800) - 40)
        let host = NSHostingController(rootView: ViewThatFits(in: .vertical) {
            Panel(model: model)
            ScrollView { Panel(model: model) }.frame(height: limit)
        }.frame(width: 350).frame(maxHeight: limit))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        panel.contentSize = host.view.fittingSize
        self.panel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        model.restoreBenchmarks()
        usageRefresh = Task {
            while !Task.isCancelled {
                await model.refreshUsage()
                if let folder = model.group.folder, !Task.isCancelled {
                    await model.group.exchange(model, folder: folder)
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        Task { await model.refreshCodexAccount() }
        localMetrics = Task {
            while !Task.isCancelled {
                model.refreshLocalMetrics()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        sampling = Task { await model.sampleHardware() }
    }

    func popoverDidClose(_ notification: Notification) {
        usageRefresh?.cancel()
        usageRefresh = nil
        localMetrics?.cancel()
        localMetrics = nil
        sampling?.cancel()
        sampling = nil
        panel?.contentViewController = nil
        panel = nil
        model.stopSampling()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(1)) {
            malloc_zone_pressure_relief(nil, 0)
        }
    }
}

@main struct MacMonitorApp {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--import-usage"]) {
            do {
                let summary = try LocalStore.refreshUsage()
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(summary))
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
