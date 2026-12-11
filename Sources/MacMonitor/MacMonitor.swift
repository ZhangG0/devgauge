#if os(macOS)
import SwiftUI
import AppKit
import MonitorCore

private enum Runner {
    // Fixed executable and arguments; never execute user-provided shell text.
    static func run(_ path: String, _ args: [String], timeout: Double) throws -> Data {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        try p.run()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { if p.isRunning { p.terminate() } }
        timer.resume(); defer { timer.cancel() }
        var output = Data()
        while let d = try pipe.fileHandleForReading.read(upToCount: 65536), !d.isEmpty {
            if output.count + d.count > 1_048_576 { p.terminate(); throw CocoaError(.fileReadTooLarge) }
            output.append(d)
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return output
    }
    static func hardware() throws -> Hardware {
        let locations = ["/opt/homebrew/bin/macmon", "/usr/local/bin/macmon"]
        guard let path = locations.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw CocoaError(.fileNoSuchFile) }
        let data = try run(path, ["pipe", "-s", "1", "-i", "1000"], timeout: 5)
        return try JSONDecoder().decode(Hardware.self, from: data)
    }
}

@MainActor final class Model: ObservableObject {
    @Published var hardware: Hardware?
    @Published var disk: String = "—"
    @Published var thermal: String = ""
    @Published var network: NetworkResult?
    @Published var networkRunning = false
    @Published var networkError = false
    @Published var usage: Ledger?
    @Published var usageBusy = false
    @Published var usageError = false
    @Published var hardwareError = false
    private var history: [NetworkResult] = []
    private var hardwareBusy = false
    func refreshHardware() async {
        guard !hardwareBusy else { return }; hardwareBusy = true; defer { hardwareBusy = false }
        let data = await Task.detached(priority: .utility) { try? Runner.hardware() }.value
        guard !Task.isCancelled else { return }
        hardware = data; hardwareError = data == nil
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let r = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]), let available = r.volumeAvailableCapacity, let total = r.volumeTotalCapacity {
            disk = String(format: "%.0f GB 可用 / %.0f GB", Double(available)/1e9, Double(total)/1e9)
        }
        switch ProcessInfo.processInfo.thermalState { case .serious: thermal = "热压力较高"; case .critical: thermal = "热压力严重"; default: thermal = "" }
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
        guard !networkRunning else { return }; networkRunning = true; networkError = false; defer { networkRunning = false }
        let result = await Task.detached(priority: .utility) { () -> NetworkResult? in
            guard let data = try? Runner.run("/usr/bin/networkQuality", ["-c", "-M", "30"], timeout: 45) else { return nil }
            return try? NetworkResult(data: data)
        }.value
        guard let result else { networkError = true; return }
        history = NetworkResult.retained(history + [result]); network = result
        do { try LocalStore.save(history, to: LocalStore.directory().appendingPathComponent("benchmarks.json")) } catch { networkError = true }
    }
    func refreshUsage() async {
        guard !usageBusy else { return }; usageBusy = true; usageError = false; defer { usageBusy = false }
        let result = await Task.detached(priority: .utility) { () -> Ledger? in
            do {
                let path = try LocalStore.directory().appendingPathComponent("usage.json")
                var ledger = try LocalStore.load(Ledger.self, from: path) ?? Ledger()
                guard ledger.version == 1 else { return nil }
                let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
                guard FileManager.default.fileExists(atPath: root.path), try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { return nil }
                try LocalStore.importUsage(root: root, ledger: &ledger)
                try LocalStore.save(ledger, to: path)
                return ledger
            } catch { return nil }
        }.value
        if let result { usage = result } else { usageError = true }
    }
}

struct Panel: View {
    @ObservedObject var model: Model
    @State private var scope = 0
    @State private var expanded = false
    private func number(_ value: Double?, _ unit: String = "", digits: Int = 0) -> String { guard let value, value.isFinite else { return "—" }; return String(format: "%.*f", digits, value) + unit }
    private func tokens(_ n: Int64) -> String { n >= 1_000_000 ? String(format: "%.2fM", Double(n)/1e6) : n >= 1000 ? String(format: "%.1fK", Double(n)/1000) : String(n) }
    private var totals: Usage? {
        let date = Date(); let day = scope == 0 ? Ledger.day(date) : scope == 1 ? Ledger.day(date.addingTimeInterval(-6*86400)) : nil
        return model.usage?.summary(from: day)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack { Text("Mac Monitor").font(.headline); Spacer(); Menu { Button("退出") { NSApp.terminate(nil) } } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).frame(width: 24) }
            Divider()
            metric("CPU", model.hardware?.cpu_active_ratio.map { $0 * 100 }, suffix: "%")
            metric("GPU", model.hardware?.gpu_active_ratio.map { $0 * 100 }, suffix: "%")
            let mem = model.hardware?.memory
            let memoryRatio = mem.flatMap { m in m.ram_total.flatMap { total in total > 0 ? m.ram_usage.map { $0 / total * 100 } : nil } }
            metric("内存", memoryRatio, suffix: "%")
            line("磁盘", model.disk)
            line("CPU 温度", number(model.hardware?.temp?.cpu_temp_avg, " °C", digits: 1))
            if let p = mem?.pressure_level, p > 0 { Text("内存压力较高").font(.caption).foregroundStyle(.orange) }
            if !model.thermal.isEmpty { Text(model.thermal).font(.caption).foregroundStyle(.orange) }
            if model.hardwareError { Text("硬件采集不可用：请安装 macmon 或检查兼容性").font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack { Text("网络").fontWeight(.medium); Spacer(); Button(model.networkRunning ? "测速中…" : "测速") { Task { await model.speedTest() } }.disabled(model.networkRunning) }
            HStack(alignment: .top) { value("下载", number(model.network?.downloadMbps, " Mbps")); Spacer(); value("上传", number(model.network?.uploadMbps, " Mbps")); Spacer(); value("延迟", number(model.network?.idleMs, " ms")) }
            if let date = model.network?.date { Text("上次测速：\(date.formatted(date: .abbreviated, time: .shortened))").font(.caption2).foregroundStyle(.secondary) }
            line("实时流量", "↓ \(number(model.hardware?.net_in.map{$0/1024}, " KB/s"))  ↑ \(number(model.hardware?.net_out.map{$0/1024}, " KB/s"))")
            if model.networkError { Text("测速或保存失败；保留上次结果").font(.caption).foregroundStyle(.orange) }
            Divider()
            HStack { Text("Codex").fontWeight(.medium); Spacer(); Button("测速") {}.disabled(true).help("待本机验证 App Server 的订阅鉴权及流式事件") }
            HStack { value("生成速度", "—"); Spacer(); value("首 Token 延迟", "—") }
            Picker("用量范围", selection: $scope) { Text("今日").tag(0); Text("7 天").tag(1); Text("累计").tag(2) }.pickerStyle(.segmented).labelsHidden()
            line("任务成功率", totals?.completionRate.map { String(format: "%.1f%%", $0*100) } ?? "—")
            if let u = totals, u.unknown > 0 { Text("\(u.unknown) 个结束事件状态不明，未计入成功率").font(.caption2).foregroundStyle(.secondary) }
            Button { expanded.toggle() } label: { HStack { Text("Token 消耗").foregroundStyle(.secondary); Spacer(); Text(totals.map { tokens($0.total) } ?? "—").monospacedDigit(); Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2) } }.buttonStyle(.plain)
            if expanded, let u = totals { line("输入", tokens(u.input)); line("其中缓存", tokens(u.cached)); line("输出", tokens(u.output)); line("其中推理", tokens(u.reasoning)) }
            if model.usageBusy { Text("正在读取本机用量…").font(.caption2).foregroundStyle(.secondary) }
            if model.usageError { Text("本机日志读取失败或不存在").font(.caption2).foregroundStyle(.orange) }
            Text("本机日志 · UTC 日界 · 部分覆盖；不等于订阅额度").font(.caption2).foregroundStyle(.secondary)
            if let l = model.usage, l.skippedRecords > 0 { Text("已跳过 \(l.skippedRecords) 条不明确或不支持的记录").font(.caption2).foregroundStyle(.secondary) }
        }.padding(14).frame(width: 330)
        .task { model.restoreNetwork(); async let usage: Void = model.refreshUsage(); while !Task.isCancelled { await model.refreshHardware(); try? await Task.sleep(for: .seconds(1)) }; _ = await usage }
    }
    func line(_ name: String, _ value: String) -> some View { HStack { Text(name).foregroundStyle(.secondary); Spacer(); Text(value).monospacedDigit() }.font(.subheadline) }
    func value(_ name: String, _ value: String) -> some View { VStack(alignment: .leading, spacing: 3) { Text(name).font(.caption).foregroundStyle(.secondary); Text(value).font(.system(.subheadline, design: .monospaced)) } }
    func metric(_ name: String, _ v: Double?, suffix: String) -> some View { HStack { Text(name).foregroundStyle(.secondary).frame(width: 36, alignment: .leading); ProgressView(value: min(100,max(0,v ?? 0)), total: 100).progressViewStyle(.linear).opacity(v == nil ? 0.25 : 1); Text(number(v, suffix)).monospacedDigit().frame(width: 48, alignment: .trailing) }.font(.subheadline) }
}
@main struct MacMonitorApp: App {
    @StateObject private var model = Model()
    var body: some Scene { MenuBarExtra("Mac Monitor", systemImage: "waveform.path.ecg") { Panel(model: model) }.menuBarExtraStyle(.window) }
}
#else
@main struct MacMonitorApp { static func main() { print("The menu bar app requires macOS 14+.") } }
#endif
