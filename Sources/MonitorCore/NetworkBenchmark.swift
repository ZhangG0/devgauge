#if os(macOS)
import Foundation

/// Bounded single-stream measurement against Cloudflare's public speed-test endpoints.
/// A manual run transfers up to 5.5 MB in each direction, all generated test bytes.
enum NetworkBenchmark {
    static func run() async throws -> NetworkResult {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: EndpointPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        func measure(upload: Bool, size: Int) async throws -> Double {
            let path = upload ? "/__up" : "/__down?bytes=\(size)"
            let url = URL(string: "https://speed.cloudflare.com" + path)!
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if upload {
                request.httpMethod = "POST"
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }

            let clock = ContinuousClock()
            let started = clock.now
            let (data, response) = if upload {
                try await session.upload(for: request, from: Data(repeating: 0, count: size))
            } else {
                try await session.data(for: request)
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  upload || data.count == size else {
                throw URLError(.badServerResponse)
            }
            let elapsed = started.duration(to: clock.now).components
            return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }

        _ = try await measure(upload: false, size: 0) // warm the TLS connection
        var latency: [Double] = []
        for _ in 0..<3 { latency.append(try await measure(upload: false, size: 0)) }
        latency.sort()
        let idle = latency[1]

        func bandwidth(upload: Bool) async -> Double? {
            var best: Double?
            for size in [250_000, 1_000_000, 4_000_000] {
                guard let elapsed = try? await measure(upload: upload, size: size), elapsed > 0 else { break }
                let rate = Double(size) * 8 / elapsed / 1e6
                best = rate
                if elapsed >= 1.5 { break }
            }
            return best
        }

        let download = await bandwidth(upload: false)
        let upload = await bandwidth(upload: true)
        return NetworkResult(date: Date(), downloadMbps: download, uploadMbps: upload, idleMs: idle * 1_000, source: .cloudflare)
    }
}

private final class EndpointPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif
