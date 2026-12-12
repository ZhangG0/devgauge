import Foundation

public struct QuotaWindow: Decodable, Identifiable, Sendable {
    public let usedPercent: Double
    public let windowDurationMins: Int?
    private let resetsAt: Int64?
    public var id = ""
    public var remaining: Double { max(0, 100 - usedPercent) }
    public var reset: Date? {
        guard let resetsAt, resetsAt > 0, resetsAt <= 253_402_300_799 else { return nil }
        return Date(timeIntervalSince1970: Double(resetsAt))
    }

    private enum CodingKeys: String, CodingKey { case usedPercent, windowDurationMins, resetsAt }
}

public struct QuotaBucket: Identifiable, Sendable {
    public let id: String
    public let label: String?
    public let plan: String?
    public let windows: [QuotaWindow]
}

public struct SubscriptionQuota: Sendable {
    public let plan: String?
    public let fetchedAt: Date
    public let buckets: [QuotaBucket]
}

public protocol QuotaProvider: Sendable {
    func readQuota() throws -> SubscriptionQuota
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
    public let name: String?
    public let deviceType: String?
    public let month: Int64?
    public let availableDiskBytes: Int64?
    public let sampledAt: Date?
    public let collecting: Bool?

    public var displayName: String {
        let cleaned = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cleaned.isEmpty ? String(id.uuidString.prefix(8)) : cleaned
    }

    public var hasHardware: Bool { cpu != nil || gpu != nil || ramGiB != nil }

    public init(id: UUID, date: Date = Date(), usage: UsageSummary?, hardware: Hardware?, traffic: Traffic?,
                name: String? = nil, deviceType: String? = nil, month: Int64? = nil,
                availableDiskBytes: Int64? = nil, sampledAt: Date? = nil, collecting: Bool? = nil) {
        self.id = id
        self.date = date
        self.name = name.map { String($0.prefix(48)) }
        self.deviceType = deviceType
        self.month = month
        self.availableDiskBytes = availableDiskBytes
        self.sampledAt = sampledAt
        self.collecting = collecting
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

    public enum Status { case current, stale, offline }

    public func status(at now: Date) -> Status {
        if now.timeIntervalSince(date) > 1800 { return .offline }
        return stale(at: now) ? .stale : .current
    }

    public func exchange(in folder: URL) throws -> [Self] {
        try Self.read(in: folder, writing: self)
    }

    public static func removeSnapshot(of id: UUID, in folder: URL) throws {
        let base = try storage(in: folder, create: false)
        let url = base.appendingPathComponent(id.uuidString + ".json")
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { }
    }

    private static func storage(in folder: URL, create: Bool) throws -> URL {
        let fm = FileManager.default
        let base = folder.appendingPathComponent("MacMonitor-Devices", isDirectory: true)
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileWriteNoPermission)
        }
        if create, !fm.fileExists(atPath: base.path) {
            do {
                try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            } catch CocoaError.fileWriteFileExists { }
        }
        let info = try base.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        return base
    }

    private static func read(in folder: URL, writing snapshot: Self) throws -> [Self] {
        let fm = FileManager.default
        let base = try storage(in: folder, create: true)
        try LocalStore.save(snapshot, to: base.appendingPathComponent(snapshot.id.uuidString + ".json"))
        var result = [snapshot]
        for url in try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) {
            guard url.pathExtension == "json", let key = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  key != snapshot.id, key.uuidString + ".json" == url.lastPathComponent,
                  let file = try? LocalStore.openPrivateRegularFile(url) else { continue }
            defer { try? file.handle.close() }
            guard file.size <= 8192, let data = try? file.handle.read(upToCount: 8193),
                  data.count <= 8192, let other = try? JSONDecoder().decode(Self.self, from: data),
                  other.id == key, other.date.timeIntervalSince1970.isFinite,
                  other.date >= Date(timeIntervalSince1970: 0), other.date <= Date.distantFuture,
                  (other.today ?? 0) >= 0, (other.week ?? 0) >= 0, (other.month ?? 0) >= 0,
                  (other.availableDiskBytes ?? 0) >= 0,
                  (other.name?.count ?? 0) <= 48,
                  other.name?.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) != true,
                  other.deviceType == nil || ["Mac", "Mac mini", "MacBook", "iMac", "Mac Studio", "Mac Pro"].contains(other.deviceType ?? ""),
                  [other.cpu, other.gpu].compactMap({ $0 }).allSatisfy({ (0...1).contains($0) }),
                  [other.ramGiB, other.download, other.upload].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 }),
                  other.sampledAt.map({ $0.timeIntervalSince1970.isFinite && $0 <= other.date }) ?? true else { continue }
            result.append(other)
        }
        return result.sorted { $0.date > $1.date }
    }
}
