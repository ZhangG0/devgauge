import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A display row pairs the newest known snapshot with whether this folder read yielded it.
public struct DevicePeer: Identifiable, Equatable, Sendable {
    public let snapshot: DeviceSnapshot
    public let lastKnown: Bool
    public var id: UUID { snapshot.id }
}

/// Only the selected folder's last-known peer snapshots are retained on this Mac.
public struct DevicePeerCache: Codable, Equatable, Sendable {
    private static let lifetime: TimeInterval = 7 * 86_400
    private static let limit = 160
    private static let maximumCacheBytes = 2_097_152
    private let scope: Data
    private var snapshots: [DeviceSnapshot]

    public init(folder: URL) {
        let url = folder.standardizedFileURL.resolvingSymlinksInPath()
        scope = Data(SHA256.hash(data: Data(url.path.utf8)))
        snapshots = []
    }

    public static func load(for folder: URL, at location: URL) throws -> Self {
        let empty = Self(folder: folder)
        let file: (handle: FileHandle, size: UInt64, stamp: RolloutFileStamp)
        do {
            file = try LocalStore.openPrivateRegularFile(location)
        } catch let error as POSIXError where error.code == .ENOENT {
            return empty
        }
        defer { try? file.handle.close() }
        guard file.size <= maximumCacheBytes,
              let data = try file.handle.read(upToCount: maximumCacheBytes + 1),
              data.count <= maximumCacheBytes,
              let cache = try? JSONDecoder().decode(Self.self, from: data),
              cache.scope == empty.scope, cache.snapshots.count <= limit else { return empty }
        return cache
    }

    /// Keep the latest timestamp even when another folder sync delivers an older copy.
    /// A missing or older peer is explicitly last-known until the folder catches up.
    public mutating func reconcile(_ observed: [DeviceSnapshot]?, ownID: UUID, at now: Date = Date()) -> [DevicePeer] {
        var rows: [UUID: DevicePeer] = [:]
        let earliest = now.addingTimeInterval(-Self.lifetime)
        let latest = now.addingTimeInterval(60)
        for snapshot in snapshots where snapshot.id != ownID && (earliest...latest).contains(snapshot.date) {
            if let previous = rows[snapshot.id], previous.snapshot.date >= snapshot.date { continue }
            rows[snapshot.id] = DevicePeer(snapshot: snapshot, lastKnown: true)
        }

        for snapshot in observed ?? [] {
            if snapshot.id != ownID, snapshot.date > latest { continue }
            if let previous = rows[snapshot.id], previous.snapshot.date > snapshot.date { continue }
            rows[snapshot.id] = DevicePeer(snapshot: snapshot, lastKnown: false)
        }

        let sorted = rows.values.sorted {
            if $0.snapshot.date != $1.snapshot.date { return $0.snapshot.date > $1.snapshot.date }
            return $0.id.uuidString < $1.id.uuidString
        }
        let peers = sorted.filter { $0.id != ownID }.prefix(Self.limit)
        snapshots = peers.map(\.snapshot).filter { $0.date >= earliest }
        let ids = Set(peers.map(\.id))
        return sorted.filter { $0.id == ownID || ids.contains($0.id) }
    }

    public static func clear(at location: URL) throws {
        if unlink(location.path) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public mutating func remove(_ device: UUID) {
        snapshots.removeAll { $0.id == device }
    }
}
