import Foundation

/// One serial delegate per local request. No redirects, proxies, credential or cookie storage.
/// Read the result only after completion, never race callbacks after a timeout.
final class LocalRuntimeRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var body = Data()
    private var complete = false
    private let limit = 2 * 1_024 * 1_024

    static func send(_ request: URLRequest, seconds: TimeInterval) -> Data? {
        guard let url = request.url, url.scheme == "http", url.host == "127.0.0.1",
              url.user == nil, url.password == nil, url.query == nil else { return nil }
        switch (url.port, url.path, request.httpMethod) {
        case (11434, "/api/ps", "GET"), (11434, "/api/generate", "POST"),
             (1234, "/v1/models", "GET"), (8080, "/v1/models", "GET"), (1337, "/v1/models", "GET"): break
        default: return nil
        }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = seconds
        config.timeoutIntervalForResource = seconds
        let response = LocalRuntimeRequest()
        let session = URLSession(configuration: config, delegate: response, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: request).resume()
        guard response.done.wait(timeout: .now() + seconds) == .success, response.complete else { return nil }
        return response.body
    }

    static func ollamaModels() -> Data? {
        guard let url = URL(string: "http://127.0.0.1:11434/api/ps") else { return nil }
        return send(URLRequest(url: url), seconds: 0.8)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= limit - body.count else { dataTask.cancel(); return }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        complete = error == nil && (task.response as? HTTPURLResponse)?.statusCode == 200
        done.signal()
    }
}

/// Owned by the collector's lock. Invalidating a snapshot also invalidates any in-flight response.
struct ModelProbeState {
    private var pending: UUID?
    private var last: Date = .distantPast

    mutating func start(force: Bool, now: Date = .now) -> UUID? {
        guard pending == nil, force || now < last || now.timeIntervalSince(last) >= 15 else { return nil }
        let id = UUID()
        pending = id
        return id
    }

    mutating func finish(_ id: UUID, now: Date = .now) -> Bool {
        guard id == pending else { return false }
        pending = nil
        last = now
        return true
    }
}
