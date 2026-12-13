import Foundation
import CoreFoundation

public struct Hardware: Codable, Sendable {
    public struct Memory: Codable, Sendable { public let ram_total: Double?, ram_usage: Double?, pressure_level: Int? }
    public struct Temperature: Codable, Sendable { public let cpu_temp_avg: Double? }
    public let cpu_active_ratio: Double?, gpu_active_ratio: Double?, memory: Memory?, temp: Temperature?
}
public struct NetworkResult: Codable, Sendable {
    public enum Source: String, Codable, Sendable { case apple, cloudflare }
    public struct Issue: Codable, Sendable, Equatable {
        public enum Phase: String, Codable, Sendable { case idleLatency, download, upload }
        public enum Reason: String, Codable, Sendable, Error { case timedOut, offline, server, invalidResponse, transport }
        public let phase: Phase
        public let reason: Reason
    }

    public enum BandwidthQuality: String, Codable, Sendable {
        case adequateSample, shortSample, variableSamples, elapsedTiming
    }

    public let date: Date, downloadMbps: Double?, uploadMbps: Double?, idleMs: Double?
    public let source: Source?
    public let issues: [Issue]?
    public let downloadQuality: BandwidthQuality?
    public let uploadQuality: BandwidthQuality?

    init(date: Date, downloadMbps: Double?, uploadMbps: Double?, idleMs: Double?, source: Source,
         issues: [Issue]? = nil, downloadQuality: BandwidthQuality? = nil, uploadQuality: BandwidthQuality? = nil) {
        self.date = date
        self.downloadMbps = downloadMbps
        self.uploadMbps = uploadMbps
        self.idleMs = idleMs
        self.source = source
        self.issues = issues
        self.downloadQuality = downloadQuality
        self.uploadQuality = uploadQuality
    }
    public init(data: Data, date: Date = Date()) throws {
        let v = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        func number(_ key: String) -> Double? {
            guard let number = v[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
            return number.doubleValue
        }
        self.date = date
        source = .apple
        issues = nil
        downloadQuality = nil
        uploadQuality = nil
        downloadMbps = number("dl_throughput").flatMap { $0 > 0 ? $0 / 1e6 : nil }
        uploadMbps = number("ul_throughput").flatMap { $0 > 0 ? $0 / 1e6 : nil }
        idleMs = number("base_rtt")
        guard downloadMbps != nil || uploadMbps != nil || idleMs != nil else { throw CocoaError(.fileReadCorruptFile) }
    }
    public static func retained(_ values: [Self], now: Date = Date()) -> [Self] { values.filter { $0.date >= now.addingTimeInterval(-7*86400) && $0.date <= now }.sorted { $0.date < $1.date } }
}
