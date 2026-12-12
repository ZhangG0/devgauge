#if os(macOS)
import Foundation
import Security

public enum NetworkBenchmarkError: Error, Equatable {
    case noMeasurements([NetworkResult.Issue])
}

/// Bounded single-stream measurement against Cloudflare's public speed-test endpoints.
/// A manual test attempts at most 21.5 MB in each direction, including retries.
enum NetworkBenchmark {
    private static let sampleSizes = [250_000, 1_000_000, 4_000_000, 8_000_000, 8_000_000]
    private static let minimumSampleSeconds = 0.01
    private static let minimumCombinedSeconds = 0.1

    struct Probe {
        let bytes: Int
        let elapsed: Double
        let transfer: Double?
        let acknowledged: Double?
    }

    private struct BandwidthSample {
        let bytes: Int
        let seconds: Double
        let hasPayloadTiming: Bool
        var mbps: Double { Double(bytes) * 8 / seconds / 1e6 }
    }

    static func run() async throws -> NetworkResult {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        return try await run { upload, size in
            try Task.checkCancellation()
            let route = upload ? "__up" : "__down"
            let url = URL(string: "https://speed.cloudflare.com/\(route)?bytes=\(size)")!
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let body = try upload ? testBytes(count: size) : nil
            if upload {
                request.httpMethod = "POST"
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }

            let policy = EndpointPolicy()
            let clock = ContinuousClock()
            let started = clock.now
            let (data, response) = if let body {
                try await session.upload(for: request, from: body, delegate: policy)
            } else {
                try await session.data(for: request, delegate: policy)
            }
            guard let http = response as? HTTPURLResponse else {
                throw NetworkResult.Issue.Reason.invalidResponse
            }
            if http.statusCode == 429 || (500..<600).contains(http.statusCode) {
                throw NetworkResult.Issue.Reason.server
            }
            guard http.statusCode == 200 else { throw NetworkResult.Issue.Reason.invalidResponse }
            if !upload {
                let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
                guard encoding == "identity", data.count == size else {
                    throw NetworkResult.Issue.Reason.invalidResponse
                }
            }

            let elapsed = started.duration(to: clock.now).components
            let wallSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            return try policy.probe(upload: upload, size: size, wallSeconds: wallSeconds)
        }
    }

    static func run(measure: (Bool, Int) async throws -> Probe) async throws -> NetworkResult {
        typealias Issue = NetworkResult.Issue
        var issues: [Issue] = []
        let testDeadline = ContinuousClock.now + .seconds(35)

        func reading(upload: Bool, size: Int, retry: Bool = false) async throws -> Result<Probe, Issue.Reason> {
            for attempt in 0...(retry ? 1 : 0) {
                try Task.checkCancellation()
                guard ContinuousClock.now < testDeadline else { return .failure(.timedOut) }
                do {
                    let probe = try await measure(upload, size)
                    try Task.checkCancellation()
                    guard probe.bytes == size, probe.elapsed.isFinite, probe.elapsed > 0 else {
                        return .failure(.invalidResponse)
                    }
                    return .success(probe)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    let reason = failureReason(error)
                    guard retry, attempt == 0, reason.retryable else { return .failure(reason) }
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
            return .failure(.transport)
        }

        _ = try await reading(upload: false, size: 0) // Warm the TLS connection.
        var latency: [Double] = []
        var latencyFailure: Issue.Reason?
        for _ in 0..<3 {
            switch try await reading(upload: false, size: 0, retry: true) {
            case .success(let probe): latency.append(probe.transfer ?? probe.elapsed)
            case .failure(let reason): latencyFailure = reason
            }
        }
        if let latencyFailure {
            issues.append(Issue(phase: .idleLatency, reason: latencyFailure))
        }
        let idle = median(latency)

        func bandwidth(upload: Bool) async throws -> (Double?, NetworkResult.BandwidthQuality?) {
            var samples: [BandwidthSample] = []
            for (index, size) in sampleSizes.enumerated() {
                switch try await reading(upload: upload, size: size, retry: index == 0) {
                case .success(let probe):
                    var seconds = probe.transfer ?? probe.elapsed
                    // A server acknowledgement prevents an early client send timestamp from inflating upload.
                    if upload, let acknowledged = probe.acknowledged, let idle {
                        seconds = max(seconds, acknowledged - idle)
                    }
                    if seconds < 0.001 { continue }
                    let sample = BandwidthSample(bytes: probe.bytes, seconds: seconds,
                                                 hasPayloadTiming: probe.transfer != nil)
                    samples.append(sample)
                    if seconds >= 1 { return summarize(samples: [sample]) }
                case .failure(let reason):
                    issues.append(Issue(phase: upload ? .upload : .download, reason: reason))
                    return summarize(samples: samples)
                }
            }
            if samples.isEmpty {
                issues.append(Issue(phase: upload ? .upload : .download, reason: .invalidResponse))
            }
            return summarize(samples: samples)
        }

        let (download, downloadQuality) = try await bandwidth(upload: false)
        let (upload, uploadQuality) = try await bandwidth(upload: true)
        try Task.checkCancellation()
        guard idle != nil || download != nil || upload != nil else {
            throw NetworkBenchmarkError.noMeasurements(issues)
        }
        return NetworkResult(date: Date(), downloadMbps: download, uploadMbps: upload,
                             idleMs: idle.map { $0 * 1_000 }, source: .cloudflare,
                             issues: issues.isEmpty ? nil : issues, downloadQuality: downloadQuality,
                             uploadQuality: uploadQuality)
    }

    private static func summarize(samples: [BandwidthSample]) -> (Double?, NetworkResult.BandwidthQuality?) {
        guard let largest = samples.map(\.bytes).max() else { return (nil, nil) }
        let largestSamples = samples.filter { $0.bytes >= largest / 2 }
        let payloadSamples = largestSamples.filter(\.hasPayloadTiming)
        let preferred = payloadSamples.isEmpty ? largestSamples : payloadSamples
        // Compare the repeated large transfers on fast links without mixing in the ramp-up.
        let repeated = preferred.filter { $0.bytes == largest }
        let candidates = repeated.count > 1 ? repeated : preferred
        let measured = candidates.filter { $0.seconds >= minimumSampleSeconds }
        let selected = measured.isEmpty ? candidates : measured
        let combinedSeconds = selected.reduce(0) { $0 + $1.seconds }
        let combinedBytes = selected.reduce(0) { $0 + $1.bytes }

        let rates = selected.map(\.mbps)
        let weightedRate = Double(combinedBytes) * 8 / combinedSeconds / 1e6
        guard !payloadSamples.isEmpty else { return (weightedRate, .elapsedTiming) }
        if let low = rates.min(), let high = rates.max(), high > low * 1.25 {
            return (low, .variableSamples)
        }
        if measured.isEmpty || combinedSeconds < minimumCombinedSeconds {
            return (weightedRate, .shortSample)
        }
        return (weightedRate, .adequateSample)
    }

    private static func median(_ values: [Double]) -> Double? {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return nil }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    private static func failureReason(_ error: Error) -> NetworkResult.Issue.Reason {
        if let reason = error as? NetworkResult.Issue.Reason { return reason }
        switch (error as? URLError)?.code {
        case .timedOut: return .timedOut
        case .notConnectedToInternet, .dataNotAllowed: return .offline
        case .badServerResponse, .redirectToNonExistentLocation, .httpTooManyRedirects: return .invalidResponse
        default: return .transport
        }
    }

    private static func testBytes(count: Int) throws -> Data {
        var data = Data(count: count)
        let result = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard result == errSecSuccess else { throw NetworkResult.Issue.Reason.transport }
        return data
    }
}

private extension NetworkResult.Issue.Reason {
    var retryable: Bool {
        switch self {
        case .timedOut, .server, .transport: return true
        case .offline, .invalidResponse: return false
        }
    }
}

private final class EndpointPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var transaction: URLSessionTaskTransactionMetrics?
    private var progressBytes: Int64 = 0

    func probe(upload: Bool, size: Int, wallSeconds: Double) throws -> NetworkBenchmark.Probe {
        try lock.withLock {
            let sent = transaction?.countOfRequestBodyBytesSent ?? progressBytes
            if upload && sent != Int64(size) {
                throw NetworkResult.Issue.Reason.invalidResponse
            }
            if !upload, let transaction, transaction.countOfResponseBodyBytesAfterDecoding != Int64(size) {
                throw NetworkResult.Issue.Reason.invalidResponse
            }

            func seconds(from earlier: Date?, to later: Date?) -> Double? {
                guard let earlier, let later else { return nil }
                let value = later.timeIntervalSince(earlier)
                return value > 0 && value <= wallSeconds ? value : nil
            }

            let request = transaction?.requestStartDate
            let firstResponse = transaction?.responseStartDate
            let acknowledged = seconds(from: request, to: firstResponse)
            let transfer: Double?
            if upload {
                transfer = seconds(from: request, to: transaction?.requestEndDate)
            } else if size > 0 {
                transfer = seconds(from: firstResponse, to: transaction?.responseEndDate)
            } else {
                transfer = acknowledged
            }
            return NetworkBenchmark.Probe(bytes: size, elapsed: wallSeconds, transfer: transfer,
                                          acknowledged: acknowledged)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { transaction = metrics.transactionMetrics.last }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        lock.withLock { progressBytes = totalBytesSent }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif
