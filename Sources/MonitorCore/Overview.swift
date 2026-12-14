import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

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

    public func codexWindows(at now: Date) -> [QuotaWindow] {
        let bucket = buckets.first { $0.id == "codex" } ?? (buckets.count == 1 ? buckets.first : nil)
        return bucket?.windows.filter { $0.reset.map { $0 > now } ?? true } ?? []
    }
}

public protocol QuotaProvider: Sendable {
    func readQuota() throws -> SubscriptionQuota
}

/// One small, replaceable snapshot per installation. Never export the ledger or account.
public struct DeviceSnapshot: Codable, Identifiable, Equatable, Sendable {
    public enum CodexCollection: String, Codable, Sendable {
        case ready, waiting, paused, partial, unavailable
    }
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
    public let codexCollection: CodexCollection?

    public var displayName: String {
        let cleaned = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cleaned.isEmpty ? String(id.uuidString.prefix(8)) : cleaned
    }

    public var hasHardware: Bool { cpu != nil || gpu != nil || ramGiB != nil }

    public init(id: UUID, date: Date = Date(), usage: UsageSummary?, hardware: Hardware?, traffic: Traffic?,
                name: String? = nil, deviceType: String? = nil, month: Int64? = nil,
                availableDiskBytes: Int64? = nil, sampledAt: Date? = nil, collecting: Bool? = nil,
                codexCollection: CodexCollection? = nil) {
        self.id = id
        self.date = date
        self.name = name.map { String($0.prefix(48)) }
        self.deviceType = deviceType
        self.month = month
        self.availableDiskBytes = availableDiskBytes
        self.sampledAt = sampledAt
        self.collecting = collecting
        self.codexCollection = codexCollection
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
        let manager = FileManager.default
        let canonical = base.appendingPathComponent(id.uuidString + ".json")
        // A sync provider can materialize a conflict as another file. Remove a
        // noncanonical copy only if its contents confirm the selected ID.
        let siblings = try manager.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        for url in siblings where url != canonical && identity(of: url)?.id == id {
            if decode(url, id: id) != nil { try unlinkSnapshot(url) }
        }
        try unlinkSnapshot(canonical)
    }

    private static func unlinkSnapshot(_ file: URL) throws {
        // unlink refuses directories at a snapshot name and never follows a link.
        if unlink(file.path) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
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
        let manager = FileManager.default
        let base = try storage(in: folder, create: true)
        try LocalStore.save(snapshot, to: base.appendingPathComponent(snapshot.id.uuidString + ".json"))
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isUbiquitousItemKey,
                                        .ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey]
        let urls = try manager.contentsOfDirectory(at: base, includingPropertiesForKeys: Array(keys))
        var peers: [UUID: (snapshot: Self, canonical: Bool)] = [:]
        let now = Date()
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let identity = identity(of: url), identity.id != snapshot.id,
                  let properties = try? url.resourceValues(forKeys: keys),
                  properties.isSymbolicLink != true else { continue }
            #if os(macOS)
            if properties.isUbiquitousItem == true, let state = properties.ubiquitousItemDownloadingStatus,
               state != .current {
                try? manager.startDownloadingUbiquitousItem(at: url)
                if state == .notDownloaded { continue }
            }
            #endif

            func consider(_ candidate: Self?, canonical: Bool) {
                guard let candidate, candidate.date <= now.addingTimeInterval(60) else { return }
                if let prior = peers[identity.id] {
                    guard candidate.date > prior.snapshot.date ||
                          (candidate.date == prior.snapshot.date && canonical && !prior.canonical) else { return }
                }
                peers[identity.id] = (candidate, canonical)
            }

            consider(decode(url, id: identity.id), canonical: identity.canonical)
            #if os(macOS)
            if properties.ubiquitousItemHasUnresolvedConflicts == true {
                for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
                    consider(decode(version.url, id: identity.id), canonical: false)
                }
            }
            #endif
        }
        return ([snapshot] + peers.values.map(\.snapshot)).sorted { $0.date > $1.date }
    }

    private static func identity(of url: URL) -> (id: UUID, canonical: Bool)? {
        guard url.pathExtension.lowercased() == "json" else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        let prefix = stem.prefix(36)
        guard let id = UUID(uuidString: String(prefix)) else { return nil }
        let suffix = stem.dropFirst(prefix.count)
        guard suffix.isEmpty || suffix.first?.isWhitespace == true || suffix.first == "(" else { return nil }
        return (id, suffix.isEmpty)
    }

    private static func decode(_ location: URL, id: UUID) -> Self? {
        guard let file = try? LocalStore.openPrivateRegularFile(location) else { return nil }
        defer { try? file.handle.close() }
        guard file.size <= 8192, let data = try? file.handle.read(upToCount: 8193),
              data.count <= 8192, let snapshot = try? JSONDecoder().decode(Self.self, from: data),
              snapshot.id == id, snapshot.date.timeIntervalSince1970.isFinite,
              snapshot.date >= Date(timeIntervalSince1970: 0), snapshot.date <= Date.distantFuture,
              (snapshot.today ?? 0) >= 0, (snapshot.week ?? 0) >= 0, (snapshot.month ?? 0) >= 0,
              (snapshot.availableDiskBytes ?? 0) >= 0,
              (snapshot.name?.count ?? 0) <= 48,
              snapshot.name?.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) != true,
              snapshot.deviceType == nil || ["Mac", "Mac mini", "MacBook", "iMac", "Mac Studio", "Mac Pro"].contains(snapshot.deviceType ?? ""),
              [snapshot.cpu, snapshot.gpu].compactMap({ $0 }).allSatisfy({ (0...1).contains($0) }),
              [snapshot.ramGiB, snapshot.download, snapshot.upload].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 }),
              snapshot.sampledAt.map({ $0.timeIntervalSince1970.isFinite && $0 <= snapshot.date }) ?? true else { return nil }
        return snapshot
    }
}
