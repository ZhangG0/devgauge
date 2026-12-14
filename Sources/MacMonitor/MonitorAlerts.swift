#if os(macOS)
import SwiftUI
import Combine
import UserNotifications

@MainActor final class MonitorAlerts {
    private let model: Model
    private var observers: Set<AnyCancellable> = []
    private var pending: Set<String> = []

    init(model: Model) { self.model = model }

    static func requestAuthorization() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
    }

    func start() {
        model.$hardware.map { ($0?.memory?.pressure_level ?? 0) >= 2 }.removeDuplicates()
            .filter { $0 }.receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.notify("memory", String(localized: "Memory pressure is elevated"))
            }.store(in: &observers)
        model.$disk.map { _ in () }.throttle(for: .seconds(10), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] in self?.checkDisk() }.store(in: &observers)
        model.$quota.compactMap { $0 }.receive(on: RunLoop.main)
            .sink { [weak self] quota in
                let threshold = UserDefaults.standard.object(forKey: "quotaAlertThreshold") as? Int ?? 10
                if quota.buckets.contains(where: { $0.windows.contains(where: { $0.remaining <= Double(threshold) }) }) {
                    self?.notify("quota", String(localized: "Codex quota is low"))
                }
            }.store(in: &observers)
    }

    private func checkDisk() {
        let threshold = UserDefaults.standard.object(forKey: "diskAlertThreshold") as? Int ?? 10
        if let free = model.diskFreePercent, free * 100 <= Double(threshold) {
            notify("disk", String(localized: "Disk space is low"))
        }
    }

    private func notify(_ id: String, _ title: String) {
        let defaults = UserDefaults.standard
        let key = "lastAlert-\(id)"
        guard defaults.bool(forKey: "alertsEnabled"),
              Date().timeIntervalSince1970 - defaults.double(forKey: key) >= 3600,
              pending.insert(id).inserted else { return }
        Task {
            defer { pending.remove(id) }
            let center = UNUserNotificationCenter.current()
            let authorization = await center.notificationSettings().authorizationStatus
            guard defaults.bool(forKey: "alertsEnabled"),
                  authorization == .authorized || authorization == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            do {
                try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                defaults.set(Date().timeIntervalSince1970, forKey: key)
            } catch {
                // A request denied by macOS must leave the next alert eligible.
            }
        }
    }
}
#endif
