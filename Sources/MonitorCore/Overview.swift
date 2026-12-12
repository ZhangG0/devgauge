import Foundation

public struct QuotaWindow: Decodable, Sendable {
    public let usedPercent: Int
    public let windowDurationMins: Int?
    private let resetsAt: Int64?
    public var remaining: Int { 100 - min(100, max(0, usedPercent)) }
    public var reset: Date? { resetsAt.map { Date(timeIntervalSince1970: Double($0)) } }
}

public protocol QuotaProvider: Sendable {
    func readQuota() throws -> [QuotaWindow]
}

/// One small, replaceable snapshot per installation. Never export the ledger or account.
public struct DeviceSnapshot: Codable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let today: Int64?
    public let week: Int64?
    public let cpu: Double?
    public let gpu: Double?
    public let download: Double?
    public let upload: Double?
    public let ramGiB: Double?

    public init(id: UUID, date: Date = Date(), usage: UsageSummary?, hardware: Hardware?, traffic: Traffic?) {
        self.id = id
        self.date = date
        today = usage?.today.total
        week = usage?.week.total
        cpu = hardware?.cpu_active_ratio
        gpu = hardware?.gpu_active_ratio
        ramGiB = hardware?.memory?.ram_usage.map { $0 / 1_073_741_824 }
        download = traffic?.downloadBytesPerSecond
        upload = traffic?.uploadBytesPerSecond
    }

    public func stale(at now: Date) -> Bool {
        now.timeIntervalSince(date) > 600 || date.timeIntervalSince(now) > 60
    }

    public static func todayTotal(_ devices: [Self], at now: Date) -> Int64? {
        let values = devices.filter { !$0.stale(at: now) && Ledger.day($0.date) == Ledger.day(now) }
            .compactMap(\.today)
        guard !values.isEmpty else { return nil }
        var sum: Int64 = 0
        for value in values {
            guard value >= 0, value <= Int64.max - sum else { return nil }
            sum += value
        }
        return sum
    }

    public func exchange(in folder: URL) throws -> [Self] {
        let fm = FileManager.default
        let base = folder.appendingPathComponent("MacMonitor-Devices", isDirectory: true)
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileWriteNoPermission)
        }
        if !fm.fileExists(atPath: base.path) {
            try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let info = try base.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        try LocalStore.save(self, to: base.appendingPathComponent(id.uuidString + ".json"))
        var result = [self]
        for url in try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) {
            guard url.pathExtension == "json", let key = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  key != id, key.uuidString + ".json" == url.lastPathComponent,
                  let file = try? LocalStore.openPrivateRegularFile(url) else { continue }
            defer { try? file.handle.close() }
            guard file.size <= 8192, let data = try? file.handle.read(upToCount: 8193),
                  data.count <= 8192, let other = try? JSONDecoder().decode(Self.self, from: data),
                  other.id == key, other.date.timeIntervalSince1970.isFinite,
                  other.date >= Date(timeIntervalSince1970: 0), other.date <= Date.distantFuture,
                  (other.today ?? 0) >= 0, (other.week ?? 0) >= 0 else { continue }
            result.append(other)
        }
        return result.sorted { $0.date > $1.date }
    }
}
