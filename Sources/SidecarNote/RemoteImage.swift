import Foundation

/// Which hosts an image in a note may be fetched from. Fetching happens as soon as the note is shown, so it must
/// not reach into this Mac or the local network.
enum RemoteImagePolicy {
    /// An IPv4 (4 bytes) or IPv6 (16 bytes) address in network order.
    typealias Address = [UInt8]

    /// HTTPS only, and every address of the host must be public. Resolves the host, so not for the main thread.
    /// The connection looks the host up again; should the answer change in between, the certificate check still
    /// keeps the request from being sent to a device that can't prove to be that host.
    static func allows(_ url: URL, resolve: (String) -> [Address] = addresses(of:)) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host()?.lowercased() else { return false }
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        // Not even looked up: ".local" would query the local network.
        guard !name.isEmpty, !["localhost", "local"].contains(name.split(separator: ".").last.map(String.init)) else { return false }
        let addresses = resolve(name)
        return !addresses.isEmpty && addresses.allSatisfy(isPublic)
    }

    static func isPublic(_ a: Address) -> Bool {
        if a.count == 4 {
            switch (a[0], a[1]) {
            case (0, _), (10, _), (127, _), (169, 254), (172, 16...31), (192, 168), (100, 64...127), (224..., _): return false
            default: return true
            }
        }
        guard a.count == 16 else { return false }
        // IPv4 addresses embedded in IPv6: mapped / compatible (covers :: and ::1), NAT64, 6to4.
        if a[..<10].allSatisfy({ $0 == 0 }), a[10] == a[11], a[10] == 0 || a[10] == 0xFF { return isPublic(Array(a[12...])) }
        if a[..<12].elementsEqual([0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]) { return isPublic(Array(a[12...])) }
        if a[0] == 0x20, a[1] == 0x02 { return isPublic(Array(a[2..<6])) }
        // Otherwise only global unicast (2000::/3), which leaves out unique local, link-local and multicast.
        return a[0] & 0xE0 == 0x20
    }

    /// Also understands every spelling of a literal address the system does (e.g. "127.1", "2130706433").
    static func addresses(of host: String) -> [Address] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        return sequence(first: list, next: { $0?.pointee.ai_next }).compactMap { entry in
            guard let info = entry?.pointee, let address = info.ai_addr else { return nil }
            switch info.ai_family {
            case AF_INET:
                return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
                }
            case AF_INET6:
                return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
            default: return nil
            }
        }
    }
}

/// Fetches images from public HTTPS hosts, up to a size, without cookies, credentials or a cache.
final class RemoteImageLoader: NSObject, URLSessionDataDelegate {
    static let maxBytes = 20 * 1024 * 1024

    private struct Load {
        var data = Data()
        let completion: (Data?) -> Void
    }

    private let configuration: URLSessionConfiguration
    private let isAllowed: (URL) -> Bool
    /// The session calls back here; `loads` is only touched on it.
    private let queue = OperationQueue()
    private var loads: [Int: Load] = [:]
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)

    init(configuration: URLSessionConfiguration = .ephemeral,
         isAllowed: @escaping (URL) -> Bool = { RemoteImagePolicy.allows($0) }) {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 60
        self.configuration = configuration
        self.isAllowed = isAllowed
        super.init()
        queue.maxConcurrentOperationCount = 1
    }

    /// `completion` gets nil when the image is refused, too large or can't be fetched; called on a background queue.
    func load(_ url: URL, completion: @escaping (Data?) -> Void) {
        check(url) { [self] allowed in
            guard allowed else { return completion(nil) }
            let task = session.dataTask(with: url)
            loads[task.taskIdentifier] = Load(completion: completion)
            task.resume()
        }
    }

    /// Looking the host up can take a while, so it happens off `queue`; `then` runs on it.
    private func check(_ url: URL, then: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let allowed = isAllowed(url)
            queue.addOperation { then(allowed) }
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url else {
            task.cancel()
            return completionHandler(nil)
        }
        check(url) { allowed in
            if !allowed { task.cancel() }
            completionHandler(allowed ? request : nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(response.expectedContentLength > Int64(Self.maxBytes) ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        loads[dataTask.taskIdentifier]?.data.append(data)
        // The announced length can be missing or wrong.
        if let load = loads[dataTask.taskIdentifier], load.data.count > Self.maxBytes { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let load = loads.removeValue(forKey: task.taskIdentifier) else { return }
        load.completion(error == nil && load.data.count <= Self.maxBytes ? load.data : nil)
    }
}
