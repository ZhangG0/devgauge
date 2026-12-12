#if os(macOS)
import SwiftUI
import MonitorCore

@MainActor final class DeviceGroup: ObservableObject {
    @Published private(set) var devices: [DeviceSnapshot] = []
    @Published private(set) var folder: URL?
    @Published private(set) var error = false
    @Published var name: String {
        didSet { UserDefaults.standard.set(name, forKey: "deviceName") }
    }
    @Published var deviceType: String {
        didSet { UserDefaults.standard.set(deviceType, forKey: "deviceType") }
    }
    @Published private(set) var hidden: Set<UUID>
    private var task: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var revision = UUID()
    private var suspended = false
    let id: UUID

    init() {
        let defaults = UserDefaults.standard
        id = defaults.string(forKey: "deviceID").flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(id.uuidString, forKey: "deviceID")
        var stale = false
        let bookmarkedFolder = defaults.data(forKey: "sharedFolderBookmark").flatMap {
            try? URL(resolvingBookmarkData: $0, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        folder = bookmarkedFolder ?? defaults.url(forKey: "sharedFolder")
        if stale, let bookmarkedFolder, let updated = try? bookmarkedFolder.bookmarkData() {
            defaults.set(updated, forKey: "sharedFolderBookmark")
            defaults.set(bookmarkedFolder, forKey: "sharedFolder")
        }
        name = defaults.string(forKey: "deviceName") ?? ""
        deviceType = defaults.string(forKey: "deviceType") ?? "Mac"
        hidden = Set((defaults.stringArray(forKey: "hiddenDevices") ?? []).compactMap(UUID.init(uuidString:)))
    }

    func configure(_ url: URL?, model: Model, removeLocalSnapshot: Bool = false) {
        let previousFolder = folder
        stop()
        devices = []
        error = false
        folder = url
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "sharedFolderBookmark")
        if let url {
            defaults.set(url, forKey: "sharedFolder")
            if let bookmark = try? url.bookmarkData() {
                defaults.set(bookmark, forKey: "sharedFolderBookmark")
            }
        } else {
            defaults.removeObject(forKey: "sharedFolder")
        }
        if removeLocalSnapshot, let previousFolder {
            let deviceID = id
            let preceding = pending
            let configuredRevision = revision
            pending = Task { [weak self] in
                await preceding?.value
                do {
                    try await Task.detached(priority: .utility) {
                        try DeviceSnapshot.removeSnapshot(of: deviceID, in: previousFolder)
                    }.value
                } catch {
                    guard self?.revision == configuredRevision else { return }
                    self?.error = true
                }
            }
        }
        start(model)
    }

    func stop() {
        task?.cancel()
        task = nil
        revision = UUID()
    }

    func suspend(_ value: Bool, model: Model) {
        suspended = value
        if value { stop() } else { start(model) }
    }

    func start(_ model: Model) {
        guard folder != nil, task == nil, !suspended else { return }
        task = Task { [weak self, weak model] in
            while !Task.isCancelled {
                guard let model else { return }
                await model.refreshUsage()
                guard !Task.isCancelled else { return }
                await self?.exchange(model)
                try? await Task.sleep(for: .seconds(120))
            }
        }
    }

    func exchange(_ model: Model) async {
        guard let folder, !suspended else { return }
        let revision = self.revision
        let preceding = pending
        let prepared = model.deviceSnapshot(id: id, name: name, type: deviceType)
        let operation = Task { [weak self] in
            await preceding?.value
            guard self?.revision == revision else { return }
            do {
                let results = try await Task.detached(priority: .utility) { try prepared.exchange(in: folder) }.value
                guard self?.revision == revision else { return }
                self?.devices = results
                self?.error = false
            } catch {
                guard self?.revision == revision else { return }
                self?.error = true
            }
        }
        pending = operation
        await operation.value
    }

    func remove(_ device: UUID) async {
        guard let folder, device != id, !suspended else { return }
        let revision = self.revision
        let preceding = pending
        let operation = Task { [weak self] in
            await preceding?.value
            guard self?.revision == revision else { return }
            do {
                try await Task.detached(priority: .utility) {
                    try DeviceSnapshot.removeSnapshot(of: device, in: folder)
                }.value
                guard self?.revision == revision else { return }
                self?.devices.removeAll { $0.id == device }
                self?.error = false
            } catch {
                guard self?.revision == revision else { return }
                self?.error = true
            }
        }
        pending = operation
        await operation.value
    }

    func hide(_ device: UUID) {
        hidden.insert(device)
        UserDefaults.standard.set(hidden.map(\.uuidString), forKey: "hiddenDevices")
    }

    func showAll() {
        hidden = []
        UserDefaults.standard.removeObject(forKey: "hiddenDevices")
    }

    func chooseFolder(model: Model) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Enable Sharing")
        panel.message = String(localized: "Choose a private folder shared by your Macs. People with access can see the device alias, hardware readings and Token totals.")
        let selected: (NSApplication.ModalResponse) -> Void = { [weak self, weak model, weak panel] response in
            if response == .OK, let url = panel?.url, let model { self?.configure(url, model: model) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: selected)
        } else {
            panel.begin(completionHandler: selected)
        }
    }
}

struct DevicesView: View {
    @ObservedObject var group: DeviceGroup
    @ObservedObject var model: Model
    private enum Confirmation {
        case stop
        case remove(UUID)
    }

    @State private var confirmation: Confirmation?
    @State private var showConfirmation = false

    private var confirmationTitle: LocalizedStringKey {
        if case .remove = confirmation { return "Remove the device snapshot?" }
        return "Stop sharing this Mac?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if group.folder != nil {
                    Button("Refresh") { Task { await group.exchange(model) } }
                    Button("Stop Sharing…") { confirm(.stop) }
                } else {
                    Button("Choose Shared Folder…") { group.chooseFolder(model: model) }
                }
                if !group.hidden.isEmpty { Button("Show Hidden Devices") { group.showAll() } }
            }
            .confirmationDialog(confirmationTitle, isPresented: $showConfirmation, presenting: confirmation) { action in
                switch action {
                case .stop:
                    Button("Stop and Remove My Snapshot", role: .destructive) {
                        group.configure(nil, model: model, removeLocalSnapshot: true)
                    }
                    Button("Stop and Keep My Snapshot") { group.configure(nil, model: model) }
                case .remove(let device):
                    Button("Remove Snapshot", role: .destructive) {
                        Task { await group.remove(device) }
                    }
                }
            } message: { action in
                if case .remove = action {
                    Text("This removes the device’s snapshot from the shared folder. If the device is still sharing, it can publish a new snapshot.")
                }
            }
            if group.error {
                Label("The last sync operation failed. Check the folder and its permissions.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            if group.folder == nil {
                Text("Use the same private iCloud Drive folder on each Mac. Sharing is off.")
                    .foregroundStyle(.secondary)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    let visible = group.devices.filter { !group.hidden.contains($0.id) }
                    if visible.isEmpty {
                        Text("Waiting for device snapshots…").foregroundStyle(.secondary)
                    }
                    ForEach(visible) { device in
                        deviceRow(device, now: timeline.date)
                        Divider()
                    }
                }
                Text("Usage is shown per Mac. A copied Codex session may appear on more than one device.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func confirm(_ action: Confirmation) {
        confirmation = action
        showConfirmation = true
    }

    private func deviceRow(_ device: DeviceSnapshot, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(device.displayName, systemImage: device.deviceType == "MacBook" ? "laptopcomputer" : "desktopcomputer")
                    .font(.headline)
                if device.id == group.id { Text("This Mac").foregroundStyle(.secondary) }
                Spacer()
                if device.id != group.id {
                    Menu("Manage Device") {
                        Button("Hide") { group.hide(device.id) }
                        Button("Remove Snapshot…", role: .destructive) {
                            confirm(.remove(device.id))
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
            }
            HStack {
                Text(String(device.id.uuidString.prefix(8))).monospaced()
                if let type = device.deviceType { Text(type) }
                switch device.status(at: now) {
                case .current: Label("Online", systemImage: "checkmark.circle")
                case .stale: Label("Stale", systemImage: "clock")
                case .offline: Label("Offline", systemImage: "minus.circle")
                }
                Text(device.date, style: .relative)
            }.font(.caption).foregroundStyle(.secondary)
            Text("Token · Today \(token(device.today)) · 7 days \(token(device.week)) · 30 days \(token(device.month))")
                .monospacedDigit()
            if device.hasHardware {
                Text("CPU \(percent(device.cpu)) · GPU \(percent(device.gpu)) · RAM \(device.ramGiB?.formatted(.number.precision(.fractionLength(1))) ?? "—") GiB")
                    .monospacedDigit()
            }
            if let available = device.availableDiskBytes {
                Text("Disk available \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file))")
            }
            if let up = device.upload, let down = device.download {
                Text("↓ \(traffic(down))   ↑ \(traffic(up))").monospacedDigit()
            }
            if let sampled = device.sampledAt {
                Text("Hardware sampled \(sampled, style: .relative)").foregroundStyle(.secondary)
            } else {
                Text(device.collecting == true ? "Waiting for hardware" : "Hardware collection paused")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func token(_ value: Int64?) -> String { value?.formatted() ?? "—" }
    private func percent(_ value: Double?) -> String {
        value?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
    }
    private func traffic(_ value: Double) -> String {
        "\((value / 1024).formatted(.number.precision(.fractionLength(0)))) KiB/s"
    }
}

struct QuotaView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Codex subscription").font(.headline)
                Spacer()
                Button(model.quotaBusy ? "Checking…" : "Refresh Limits") { Task { await model.refreshQuota() } }
                    .disabled(model.quotaBusy || model.codexRunning || model.codexChecking || model.codexSigningIn)
            }
            if model.quotaError {
                Label("Could not refresh limits. Check sign-in and retry.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            if let overview = model.quota { SubscriptionQuotaRows(overview: overview) }
        }
    }
}

struct SubscriptionQuotaRows: View {
    let overview: SubscriptionQuota

    private func duration(_ minutes: Int?) -> String {
        guard let minutes else { return String(localized: "Window") }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .short
        return formatter.string(from: Double(minutes) * 60) ?? String(localized: "Window")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let plan = overview.plan { Text("Plan: \(plan)") }
            Text("Last checked \(overview.fetchedAt, format: .dateTime.month().day().hour().minute())")
                .foregroundStyle(.secondary)
            ForEach(overview.buckets) { bucket in
                if bucket.windows.isEmpty {
                    LabeledContent(bucket.label ?? bucket.id) { Text("Unlimited") }
                } else {
                    Text(bucket.label ?? bucket.id).fontWeight(.medium)
                    ForEach(bucket.windows) { window in
                        LabeledContent {
                            VStack(alignment: .trailing) {
                                let used = (window.usedPercent / 100).formatted(.percent.precision(.fractionLength(0...1)))
                                let left = (window.remaining / 100).formatted(.percent.precision(.fractionLength(0...1)))
                                Text("\(used) used · \(left) remaining").monospacedDigit()
                                if let reset = window.reset {
                                    Text(reset, format: .dateTime.month().day().hour().minute())
                                        .foregroundStyle(.secondary)
                                    TimelineView(.periodic(from: .now, by: 60)) { timeline in
                                        if reset > timeline.date {
                                            Text("Resets \(reset, style: .relative)").foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        } label: { Text(duration(window.windowDurationMins)) }
                    }
                }
            }
        }
    }
}
#endif
