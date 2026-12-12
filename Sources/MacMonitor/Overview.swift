#if os(macOS)
import SwiftUI
import MonitorCore

@MainActor final class DeviceGroup: ObservableObject {
    @Published private(set) var devices: [DeviceSnapshot] = []
    @Published private(set) var folder: URL?
    @Published private(set) var error = false
    private var task: Task<Void, Never>?
    let id: UUID

    init() {
        let defaults = UserDefaults.standard
        id = defaults.string(forKey: "deviceID").flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(id.uuidString, forKey: "deviceID")
        folder = defaults.url(forKey: "sharedFolder")
    }

    func configure(_ url: URL?, model: Model) {
        task?.cancel()
        devices = []
        error = false
        folder = url
        UserDefaults.standard.set(url, forKey: "sharedFolder")
        start(model)
    }

    func start(_ model: Model) {
        guard let folder else { return }
        task = Task { [weak model] in
            while !Task.isCancelled {
                guard let model else { return }
                await model.refreshUsage()
                guard !Task.isCancelled else { return }
                await exchange(model, folder: folder)
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private var syncing = false
    func exchange(_ model: Model, folder: URL) async {
        guard !syncing, self.folder == folder else { return }
        syncing = true
        defer { syncing = false }
        let sample = DeviceSnapshot(id: id, usage: model.currentUsage, hardware: model.hardware, traffic: model.traffic)
        do {
            let results = try await Task.detached(priority: .utility) { try sample.exchange(in: folder) }.value
            guard self.folder == folder else { return }
            devices = results
            error = false
        } catch {
            if self.folder == folder { self.error = true }
        }
    }
}

struct DevicesView: View {
    @ObservedObject var group: DeviceGroup
    @ObservedObject var model: Model
    @AppStorage("showDevices") private var expanded = false

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "启用多机同步"
        panel.message = "请选择各台 Mac 共用的私人同步目录。能访问目录的人可看到设备代号、用量、硬件与网速快照。"
        panel.begin { response in
            if response == .OK, let url = panel.url { group.configure(url, model: model) }
        }
    }

    var body: some View {
        DisclosureGroup("多台 Mac", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                if let folder = group.folder {
                    HStack {
                        Text("本机 " + String(group.id.uuidString.prefix(6)))
                        Spacer()
                        Button("刷新") { Task { await group.exchange(model, folder: folder) } }
                        Button("停止同步") { group.configure(nil, model: model) }
                    }
                    if group.error { Text("无法同步，请检查目录权限和连接").foregroundStyle(.orange) }
                    let now = Date()
                    let total = DeviceSnapshot.todayTotal(group.devices, at: now)
                    Text("今日合计 · UTC  " + (total.map { $0.formatted() } ?? "—"))
                        .fontWeight(.medium)
                    ForEach(group.devices) { device in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(String(device.id.uuidString.prefix(6))).monospaced()
                                Text(device.date, style: .relative)
                                if device.stale(at: now) { Text("已过期").foregroundStyle(.orange) }
                                Spacer()
                                Text((device.today.map { $0.formatted() } ?? "—") + " Token")
                            }
                            if let cpu = device.cpu, let gpu = device.gpu, let ram = device.ramGiB {
                                Text(String(format: "CPU %.0f%%   GPU %.0f%%   RAM %.1f GiB", cpu*100, gpu*100, ram))
                            }
                            if let down = device.download, let up = device.upload {
                                Text(String(format: "↓ %.0f   ↑ %.0f KiB/s", down/1024, up/1024))
                            }
                        }
                    }
                    Text("仅合计当日 10 分钟内更新的设备。跨机复制的日志可能重复计算。停止同步会保留已有快照。")
                        .foregroundStyle(.secondary)
                } else {
                    Text("每台 Mac 选择同一个私人同步目录。每 5 分钟共享用量，面板打开时附带硬件与流量。不会共享对话或账号。")
                    Button("选择共享目录…", action: choose)
                }
            }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct QuotaView: View {
    @ObservedObject var model: Model
    @State private var windows: [QuotaWindow] = []
    @State private var checked: Date?
    @State private var busy = false
    @State private var failed = false

    private func duration(_ minutes: Int?) -> String {
        guard let n = minutes else { return "窗口" }
        if n % 1440 == 0 { return "\(n / 1440) 天" }
        if n % 60 == 0 { return "\(n / 60) 小时" }
        return "\(n) 分钟"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Codex 订阅额度").foregroundStyle(.secondary)
                Spacer()
                if let checked { Text(checked, style: .time).foregroundStyle(.secondary) }
                Button(busy ? "查询中…" : "查询额度") {
                    busy = true
                    failed = false
                    windows = []
                    checked = nil
                    Task {
                        defer { busy = false }
                        do {
                            windows = try await Task.detached(priority: .utility) { try CodexQuota().readQuota() }.value
                            checked = Date()
                        } catch { failed = true }
                    }
                }.disabled(busy || model.codexRunning || model.codexChecking)
            }
            if failed { Text("无法获取额度，请检查登录状态或稍后重试").foregroundStyle(.orange) }
            ForEach(windows.indices, id: \.self) { index in
                let window = windows[index]
                HStack {
                    Text("\(duration(window.windowDurationMins)) 剩余 \(window.remaining)%")
                    Spacer()
                    if let reset = window.reset {
                        Text(reset.formatted(date: .abbreviated, time: .shortened) + " 重置")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }.font(.caption)
    }
}
#endif
