#if os(macOS)
import SwiftUI
import MonitorCore

@MainActor final class DeviceGroup: ObservableObject {
    @Published private(set) var devices: [DevicePeer] = []
    @Published private(set) var folder: URL?
    @Published private(set) var error = false
    enum ReceiptSharing { case off, enabled, removalPending, unavailable }
    @Published private(set) var receiptSharing: ReceiptSharing = .off
    @Published private(set) var receiptSettingsBusy = false
    @Published private(set) var receiptSyncError = false
    @Published private(set) var sharedUsage: SharedUsageTotals?
    @Published private(set) var receiptFingerprint: String?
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

    private var receiptRemovalFolders: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "receiptRemovalFolders") ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "receiptRemovalFolders") }
    }

    var hasPendingReceiptRemoval: Bool { !receiptRemovalFolders.isEmpty }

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
        loadReceiptSharing()
    }

    private func configure(_ url: URL?, model: Model, removeLocalSnapshot: Bool = false) {
        let previousFolder = folder
        stop()
        devices = []
        error = false
        folder = url
        sharedUsage = nil
        receiptSyncError = false
        loadReceiptSharing()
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
        if let previousFolder {
            let deviceID = id
            let preceding = pending
            let configuredRevision = revision
            pending = Task { [weak self] in
                await preceding?.value
                do {
                    try await Task.detached(priority: .utility) {
                        // Purge the local cache before switching or stopping sharing.
                        let cleared = Result { try DevicePeerCache.clear(at: Self.cacheFile()) }
                        if removeLocalSnapshot {
                            try DeviceSnapshot.removeSnapshot(of: deviceID, in: previousFolder)
                        }
                        try cleared.get()
                    }.value
                } catch {
                    guard self?.revision == configuredRevision else { return }
                    self?.error = true
                }
            }
        }
        start(model)
    }

    private func loadReceiptSharing() {
        receiptFingerprint = nil
        guard let folder else { receiptSharing = .off; return }
        if receiptRemovalFolders.contains(folder.standardizedFileURL.path) {
            receiptSharing = .removalPending
            return
        }
        do {
            let store = try LocalStore.directory()
            let consent = try SharedUsageSync.load(folder: folder, store: store)
            receiptSharing = consent.map { $0.removalPending ? .removalPending : .enabled } ?? .off
            receiptFingerprint = consent?.fingerprint
        } catch {
            receiptSharing = .unavailable
        }
    }

    func enableReceipts(in selectedFolder: URL, expectedNamespaceID: Data?, model: Model) async {
        guard folder == selectedFolder, receiptSharing == .off, !receiptSettingsBusy else { return }
        receiptSettingsBusy = true
        let preceding = pending
        let operation = Task {
            await preceding?.value
            do {
                try await Task.detached(priority: .utility) {
                    let store = try LocalStore.directory()
                    _ = try SharedUsageSync.enable(folder: selectedFolder, store: store,
                                                   expectedNamespaceID: expectedNamespaceID)
                }.value
                receiptSyncError = false
            } catch {
                receiptSyncError = true
            }
            loadReceiptSharing()
        }
        pending = operation
        await operation.value
        receiptSettingsBusy = false
        if receiptSharing == .enabled { await exchange(model) }
    }

    @discardableResult
    func disableReceipts() async -> Bool {
        guard let folder, !receiptSettingsBusy else { return false }
        guard receiptSharing != .off else { return true }
        receiptSettingsBusy = true
        let folderPath = folder.standardizedFileURL.path
        receiptRemovalFolders.insert(folderPath)
        receiptSharing = .removalPending
        sharedUsage = nil
        defer { receiptSettingsBusy = false }
        let preceding = pending
        let operation = Task {
            await preceding?.value
            do {
                try await Task.detached(priority: .utility) {
                    try SharedUsageSync.disable(folder: folder, store: LocalStore.directory())
                }.value
                receiptRemovalFolders.remove(folderPath)
                receiptSharing = .off
                receiptFingerprint = nil
                receiptSyncError = false
            } catch {
                receiptSyncError = true
            }
        }
        pending = operation
        await operation.value
        return receiptSharing == .off
    }

    func stopSharing(model: Model, removeLocalSnapshot: Bool) async {
        guard folder != nil, !receiptSettingsBusy else { return }
        stop()
        await disableReceipts()
        configure(nil, model: model, removeLocalSnapshot: removeLocalSnapshot)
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
            guard let self, self.revision == revision else { return }
            let result = await Task.detached(priority: .utility) {
                Self.synchronize(prepared, in: folder)
            }.value
            guard self.revision == revision else { return }
            self.devices = result.rows
            self.error = result.failed
            guard self.receiptSharing == .enabled, !self.receiptSettingsBusy else { return }
            let usage = await Task.detached(priority: .utility) {
                Result { try SharedUsageSync.synchronize(folder: folder, store: LocalStore.directory()) }
            }.value
            guard self.revision == revision, self.receiptSharing == .enabled else { return }
            switch usage {
            case .success(let totals):
                self.sharedUsage = totals
                self.receiptSyncError = false
            case .failure:
                self.sharedUsage = nil
                self.receiptSyncError = true
            }
        }
        pending = operation
        await operation.value
    }

    private nonisolated static func cacheFile() throws -> URL {
        try LocalStore.directory().appendingPathComponent("device-peer-cache.json")
    }

    private nonisolated static func synchronize(_ local: DeviceSnapshot, in folder: URL) -> (rows: [DevicePeer], failed: Bool) {
        let path = try? cacheFile()
        var cache = path.flatMap { try? DevicePeerCache.load(for: folder, at: $0) } ?? DevicePeerCache(folder: folder)
        let previous = cache
        let result = try? local.exchange(in: folder)
        let peers = cache.reconcile(result, ownID: local.id)
        if let path, cache != previous { try? LocalStore.save(cache, to: path) }
        return (peers, result == nil)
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
                    let path = try Self.cacheFile()
                    var cache = try DevicePeerCache.load(for: folder, at: path)
                    let previous = cache
                    cache.remove(device)
                    if cache != previous { try LocalStore.save(cache, to: path) }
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
        panel.message = String(localized: "Choose a private folder shared by your Macs. People with access can see the device alias, hardware readings, Codex collection status and Token totals.")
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
        case enableReceipts(URL, Data?)
        case disableReceipts
    }

    @State private var confirmation: Confirmation?
    @State private var showConfirmation = false
    @State private var checkingNamespace = false
    @State private var namespaceCheckFailed = false

    private var confirmationTitle: LocalizedStringKey {
        switch confirmation {
        case .remove: "Remove the device snapshot?"
        case .enableReceipts(_, .some): "Join this shared usage group?"
        case .enableReceipts(_, .none): "Create a shared usage group?"
        case .disableReceipts: "Stop sharing request receipts?"
        default: "Stop sharing this Mac?"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if group.folder != nil {
                    Button("Refresh") { Task { await group.exchange(model) } }
                    Button("Stop Sharing…") { confirm(.stop) }
                        .disabled(group.receiptSettingsBusy)
                } else {
                    Button("Choose Shared Folder…") { group.chooseFolder(model: model) }
                }
                if !group.hidden.isEmpty { Button("Show Hidden Devices") { group.showAll() } }
            }
            .confirmationDialog(confirmationTitle, isPresented: $showConfirmation, presenting: confirmation) { action in
                switch action {
                case .stop:
                    Button("Stop and Remove My Snapshot", role: .destructive) {
                        Task { await group.stopSharing(model: model, removeLocalSnapshot: true) }
                    }
                    Button("Stop and Keep My Snapshot") {
                        Task { await group.stopSharing(model: model, removeLocalSnapshot: false) }
                    }
                case .remove(let device):
                    Button("Remove Snapshot", role: .destructive) {
                        Task { await group.remove(device) }
                    }
                case .enableReceipts(let folder, let namespace):
                    Button(LocalizedStringKey(namespace == nil ? "Create Group and Share" : "Join Group and Share")) {
                        Task { await group.enableReceipts(in: folder, expectedNamespaceID: namespace, model: model) }
                    }
                case .disableReceipts:
                    Button("Stop and Remove My Receipts", role: .destructive) {
                        Task { await group.disableReceipts() }
                    }
                }
            } message: { action in
                switch action {
                case .remove:
                    Text("This removes the device’s snapshot from the shared folder. If the device is still sharing, it can publish a new snapshot.")
                case .stop, .disableReceipts:
                    Text("This Mac stops publishing request receipts and attempts to remove its files. If the folder is unavailable, reopen the same folder to retry removal. Your sync provider may keep earlier file versions.")
                case .enableReceipts(_, let namespace):
                    if let namespace {
                        let fingerprint = namespace.prefix(8).map { String(format: "%02x", $0) }.joined()
                        Text("Group fingerprint: \(fingerprint). Match it on your Macs before joining.")
                    }
                    Text("People with folder access can read separate request records for up to 30 UTC days. Each contains a group-specific request ID, UTC date and input, cached, output and reasoning token counts. Account details, file paths and conversation contents stay on this Mac.")
                }
            }
            if group.error {
                Label("The last sync operation failed. Check the folder and its permissions.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            if group.folder == nil {
                if group.hasPendingReceiptRemoval {
                    Text("Sharing is off. Some receipt files may remain. Reopen the same folder to retry removal.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Choose the same private shared folder on each Mac. Sharing is off.")
                        .foregroundStyle(.secondary)
                }
            } else {
                sharedUsageControls
                Divider()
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

    private var sharedUsageControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Deduplicated Token Usage").font(.headline)
                Spacer()
                switch group.receiptSharing {
                case .off:
                    Button("Set Up…") { inspectNamespace() }
                        .disabled(checkingNamespace || group.receiptSettingsBusy)
                case .enabled:
                    Button("Stop Sharing Receipts…") { confirm(.disableReceipts) }
                        .disabled(group.receiptSettingsBusy)
                case .removalPending, .unavailable:
                    Button("Retry Receipt Removal") { Task { await group.disableReceipts() } }
                        .disabled(group.receiptSettingsBusy)
                }
            }
            if group.receiptSharing == .enabled, let fingerprint = group.receiptFingerprint {
                Text("Group fingerprint: \(fingerprint)").font(.caption.monospaced()).textSelection(.enabled)
            }
            if group.receiptSettingsBusy || checkingNamespace {
                ProgressView().controlSize(.small)
            }
            if namespaceCheckFailed {
                Text("Could not verify the receipt group in this folder. Check that it has finished syncing.")
                    .foregroundStyle(.secondary)
            }
            if group.receiptSharing == .unavailable {
                Text("Could not read this Mac’s receipt sharing settings.")
                    .foregroundStyle(.secondary)
            } else if group.receiptSharing == .removalPending {
                Text("Receipt publishing is paused. The app could not confirm removal from the shared folder.")
                    .foregroundStyle(.secondary)
            } else if group.receiptSyncError {
                Text("Could not sync verified request receipts. Check the folder, group fingerprint and sync status.")
                    .foregroundStyle(.secondary)
            } else if let usage = group.sharedUsage {
                Text("Verified subtotal · Today \(token(usage.today)) · 7 days \(token(usage.week)) · 30 days \(token(usage.month))")
                    .monospacedDigit()
                Text(LocalizedStringKey(usage.hasIncompleteCoverage
                     ? "Some history or devices have incomplete receipt coverage. UTC days."
                     : "Includes verified receipts from participating Macs. UTC days."))
                    .font(.caption).foregroundStyle(.secondary)
                Text("Verified \(usage.refreshedAt, style: .relative) ago")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(LocalizedStringKey(group.receiptSharing == .enabled
                     ? "Waiting for verified receipts…"
                     : "Enable on each Mac to count copied Codex requests once."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func inspectNamespace() {
        guard let folder = group.folder else { return }
        checkingNamespace = true
        namespaceCheckFailed = false
        Task {
            defer { checkingNamespace = false }
            do {
                let namespace = try await Task.detached(priority: .utility) {
                    try SharedUsageDirectory.discoverNamespaceID(inSelectedFolder: folder)
                }.value
                guard group.folder == folder else { return }
                confirm(.enableReceipts(folder, namespace))
            } catch {
                namespaceCheckFailed = true
            }
        }
    }

    private func confirm(_ action: Confirmation) {
        confirmation = action
        showConfirmation = true
    }

    private func deviceRow(_ peer: DevicePeer, now: Date) -> some View {
        let device = peer.snapshot
        return VStack(alignment: .leading, spacing: 6) {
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
                DevicePeerStatus(peer: peer, now: now)
                Text(device.date, style: .relative)
            }.font(.caption).foregroundStyle(.secondary)
            if let state = device.codexCollection {
                Text(collectionLabel(state)).font(.caption).foregroundStyle(.secondary)
            }
            if Ledger.day(device.date) == Ledger.day(now) {
                Text("Token · Today \(token(device.today)) · 7 days \(token(device.week)) · 30 days \(token(device.month))")
                    .monospacedDigit()
            } else {
                Text("Token at last snapshot · 1 day \(token(device.today)) · 7 days \(token(device.week)) · 30 days \(token(device.month))")
                    .monospacedDigit()
            }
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

    private func collectionLabel(_ state: DeviceSnapshot.CodexCollection) -> LocalizedStringKey {
        switch state {
        case .ready: "Codex collection available"
        case .waiting: "Waiting for Codex usage"
        case .paused: "Codex import paused"
        case .partial: "Codex usage partially available"
        case .unavailable: "Codex collection unavailable"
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

struct DevicePeerStatus: View {
    let peer: DevicePeer
    let now: Date

    var body: some View {
        let status = peer.snapshot.status(at: now)
        switch status {
        case .current:
            if peer.lastKnown { Label("Last known", systemImage: "clock") }
            else { Label("Online", systemImage: "checkmark.circle") }
        case .stale:
            Label("Stale", systemImage: "clock")
        case .offline:
            Label("Offline", systemImage: "minus.circle")
        }
        if peer.lastKnown && status != .current { Text("Last known") }
    }
}

struct QuotaView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Codex subscription").font(.headline)
                Spacer()
                Button(model.quotaBusy ? "Checking…" : "Check Remaining Quota") { Task { await model.refreshQuota() } }
                    .disabled(model.quotaBusy || model.codexRunning || model.codexChecking || model.codexSigningIn)
            }
            if model.quotaError {
                Label("Could not check remaining quota. Check sign-in and retry.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            if let overview = model.quota { SubscriptionQuotaRows(overview: overview) }
        }
    }
}

struct SubscriptionQuotaRows: View {
    let overview: SubscriptionQuota

    private var planName: String? {
        overview.plan.map { $0.lowercased() == "prolite" ? "Pro Lite" : $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { metadata }
                VStack(alignment: .leading, spacing: 3) { metadata }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(overview.buckets) { bucket in
                VStack(alignment: .leading, spacing: 8) {
                    if overview.buckets.count > 1 || bucket.label != nil {
                        Text(bucket.label ?? bucket.id)
                            .font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                    }
                    if bucket.windows.isEmpty {
                        Label("Unlimited", systemImage: "infinity")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                    } else if bucket.windows.count == 1, let window = bucket.windows.first {
                        QuotaWindowCard(window: window)
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: 2),
                                  spacing: 10) {
                            ForEach(bucket.windows) { window in
                                QuotaWindowCard(window: window)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var metadata: some View {
        if let planName { Text("Plan: \(planName)") }
        let checked = overview.fetchedAt.formatted(.dateTime.month().day().hour().minute())
        Text("Last checked \(checked)")
    }
}

private struct QuotaWindowCard: View {
    let window: QuotaWindow

    var body: some View {
        let used = (window.usedPercent / 100).formatted(.percent.precision(.fractionLength(0...1)))
        let left = (window.remaining / 100).formatted(.percent.precision(.fractionLength(0...1)))
        VStack(alignment: .leading, spacing: 8) {
            Text(quotaWindowDuration(window.windowDurationMins))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(left).font(.title2.weight(.semibold)).monospacedDigit()
                Text("Remaining").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Text("Used \(used)").font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(Color.accentColor)
                        .frame(width: geometry.size.width * min(1, max(0, window.remaining / 100)))
                }
            }
            .frame(height: 5)
            .accessibilityHidden(true)
            if let reset = window.reset {
                let resetTime = reset.formatted(.dateTime.month().day().hour().minute())
                TimelineView(.periodic(from: .now, by: 60)) { timeline in
                    VStack(alignment: .leading, spacing: 3) {
                        Label { Text("Resets at \(resetTime)") } icon: { Image(systemName: "clock") }
                        if reset > timeline.date {
                            let formatter = RelativeDateTimeFormatter()
                            let remaining = formatter.localizedString(for: reset, relativeTo: timeline.date)
                            Text("Resets \(remaining)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }
}
func quotaWindowDuration(_ minutes: Int?) -> String {
    guard let minutes else { return String(localized: "Window") }
    let formatter = DateComponentsFormatter()
    formatter.allowedUnits = [.day, .hour, .minute]
    formatter.unitsStyle = .short
    return formatter.string(from: Double(minutes) * 60) ?? String(localized: "Window")
}
#endif
