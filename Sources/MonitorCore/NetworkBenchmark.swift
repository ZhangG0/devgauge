#if os(macOS)
import Foundation
import Security

public enum NetworkBenchmarkError: Error, Equatable {
    case noMeasurements([NetworkResult.Issue])
}

/// Bounded single-stream measurement against Cloudflare's public speed-test endpoints.
/// A manual test attempts at most 21.5 MB in each direction, including retries.
enum NetworkBenchmark {
    private static let sampleSizes = [250_000, 1_000_000, 4_000_000, 16_000_000]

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
            let path = upload ? "/__up" : "/__down?bytes=\(size)"
            let url = URL(string: "https://speed.cloudflare.com" + path)!
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let body = try upload ? testBytes(count: size) : nil
            if upload {
                request.httpMethod = "POST"
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }

            let probe = EndpointPolicy(download: !upload && size > 0)
            let clock = ContinuousClock()
            let started = clock.now
            let (data, response) = if let body {
                try await session.upload(for: request, from: body, delegate: probe)
            } else {
                try await session.data(for: request, delegate: probe)
            }
            guard let http = response as? HTTPURLResponse else {
                throw NetworkResult.Issue.Reason.invalidResponse
            }
            if http.statusCode == 429 || (500..<600).contains(http.statusCode) {
                throw NetworkResult.Issue.Reason.server
            }
            guard http.statusCode == 200, upload || data.count == size else {
                throw NetworkResult.Issue.Reason.invalidResponse
            }

            let elapsed = started.duration(to: clock.now).components
            let wallSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            return probe.measuredSeconds(maximum: wallSeconds) ?? wallSeconds
        }
    }

    static func run(measure: (Bool, Int) async throws -> Double) async throws -> NetworkResult {
        typealias Issue = NetworkResult.Issue
        var issues: [Issue] = []
        let testDeadline = ContinuousClock.now + .seconds(35)

        func reading(upload: Bool, size: Int, retry: Bool = false) async throws -> Result<Double, Issue.Reason> {
            for attempt in 0...(retry ? 1 : 0) {
                try Task.checkCancellation()
                guard ContinuousClock.now < testDeadline else { return .failure(.timedOut) }
                do {
                    let elapsed = try await measure(upload, size)
                    try Task.checkCancellation()
                    guard elapsed.isFinite, elapsed > 0 else { return .failure(.invalidResponse) }
                    return .success(elapsed)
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
            case .success(let elapsed): latency.append(elapsed * 1000)
            case .failure(let reason): latencyFailure = reason
            }
        }
        if let latencyFailure {
            issues.append(Issue(phase: .idleLatency, reason: latencyFailure))
        }
        let idle = median(latency)

        func bandwidth(upload: Bool) async throws -> Double? {
            var rate: Double?
            for size in sampleSizes {
                switch try await reading(upload: upload, size: size, retry: size == sampleSizes[0]) {
                case .success(let elapsed):
                    rate = Double(size) * 8 / elapsed / 1e6
                    if elapsed >= 1 { return rate }
                case .failure(let reason):
                    issues.append(Issue(phase: upload ? .upload : .download, reason: reason))
                    return rate
                }
            }
            return rate
        }

        let download = try await bandwidth(upload: false)
        let upload = try await bandwidth(upload: true)
        try Task.checkCancellation()
        guard idle != nil || download != nil || upload != nil else {
            throw NetworkBenchmarkError.noMeasurements(issues)
        }
        return NetworkResult(date: Date(), downloadMbps: download, uploadMbps: upload, idleMs: idle,
                             source: .cloudflare, issues: issues.isEmpty ? nil : issues)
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
    private let download: Bool
    private let lock = NSLock()
    private var seconds: Double?

    init(download: Bool) {
        self.download = download
    }

    func measuredSeconds(maximum: Double) -> Double? {
        lock.withLock {
            guard let seconds, seconds > 0, seconds <= maximum else { return nil }
            return seconds
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let transaction = metrics.transactionMetrics.last, let request = transaction.requestStartDate,
              let response = download ? transaction.responseEndDate : transaction.responseStartDate else { return }
        lock.withLock { seconds = response.timeIntervalSince(request) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif
