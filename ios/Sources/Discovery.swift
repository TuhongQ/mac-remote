import Foundation
import Darwin

struct DiscoveredComputer: Identifiable {
    let name: String
    let address: RemoteAddress
    let ipAddresses: [String]
    let isBonjour: Bool

    var id: RemoteAddress { address }

    func matches(_ other: RemoteAddress) -> Bool {
        address.port == other.port && (address.host == other.host || ipAddresses.contains(other.host))
    }
}

final class LocalDiscovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published private(set) var computers: [DiscoveredComputer] = []
    @Published private(set) var checking = false
    private var browser: NetServiceBrowser?
    private var services: [NetService] = []
    private var bonjour: [ObjectIdentifier: DiscoveredComputer] = [:]
    private var probed: [RemoteAddress: DiscoveredComputer] = [:]
    private var scan: Task<Void, Never>?

    func start() {
        guard browser == nil else { return }
        let browser = NetServiceBrowser()
        self.browser = browser
        browser.delegate = self
        browser.searchForServices(ofType: "_watchbridge._tcp.", inDomain: "local.")
        checking = true
        scan = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await Self.probeLegacyHosts { [weak self] address in
                guard let self, !Task.isCancelled else { return }
                self.probed[address] = DiscoveredComputer(
                    name: "遥控电脑", address: address, ipAddresses: [address.host], isBonjour: false)
                self.publish()
            }
            guard !Task.isCancelled else { return }
            self?.checking = false
        }
    }

    func refresh() {
        stop()
        bonjour.removeAll()
        probed.removeAll()
        publish()
        start()
    }

    func stop() {
        scan?.cancel()
        scan = nil
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        for service in services {
            service.delegate = nil
            service.stop()
        }
        services.removeAll()
        bonjour.removeAll()
        probed.removeAll()
        publish()
        checking = false
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browser === self.browser else { return }
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard let existing = services.first(where: { $0 == service }) else { return }
        existing.delegate = nil
        existing.stop()
        services.removeAll { $0 === existing }
        bonjour.removeValue(forKey: ObjectIdentifier(existing))
        publish()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let hostname = sender.hostName, sender.port > 0 else { return }
        let host = hostname.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let addresses = (sender.addresses ?? []).compactMap(Self.numericAddress)
        let address = RemoteAddress(host: host, port: sender.port, secure: false)
        let name = host.components(separatedBy: ".").first ?? "Mac"
        bonjour[ObjectIdentifier(sender)] = DiscoveredComputer(
            name: name, address: address, ipAddresses: addresses, isBonjour: true)
        publish()
    }

    private func publish() {
        var entries = Array(bonjour.values)
        entries += probed.values.filter { candidate in
            !bonjour.values.contains { $0.matches(candidate.address) }
        }
        var seen = Set<RemoteAddress>()
        computers = entries.sorted { ($0.name, $0.address.label) < ($1.name, $1.address.label) }
            .filter { seen.insert($0.address).inserted }
    }

    private static func numericAddress(_ data: Data) -> String? {
        data.withUnsafeBytes { bytes in
            guard bytes.count >= MemoryLayout<sockaddr>.size,
                  let pointer = bytes.baseAddress?.assumingMemoryBound(to: sockaddr.self),
                  Int(pointer.pointee.sa_len) <= bytes.count else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(pointer, socklen_t(pointer.pointee.sa_len),
                                     &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            return result == 0 ? String(cString: host) : nil
        }
    }

    // Windows v0.1.0 does not advertise Bonjour. Only check the existing
    // WatchBridge service on the current Wi-Fi IPv4 subnet and default port.
    private static func wifiNeighbors() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(first) }
        var node: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = node {
            let item = interface.pointee
            node = item.ifa_next
            guard String(cString: item.ifa_name) == "en0",
                  item.ifa_flags & UInt32(IFF_UP) != 0,
                  let ip = item.ifa_addr, ip.pointee.sa_family == UInt8(AF_INET),
                  let mask = item.ifa_netmask else { continue }
            let local = ip.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let networkMask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let network = local & networkMask
            let broadcast = local | ~networkMask
            guard broadcast - network > 1 else { return [] }
            let firstHost = max(network + 1, local & 0xffffff00)
            let lastHost = min(broadcast - 1, local | 0xff)
            return (firstHost...lastHost).filter { $0 != local }.map { ip in
                [24, 16, 8, 0].map { String((ip >> $0) & 255) }.joined(separator: ".")
            }
        }
        return []
    }

    @MainActor
    private static func probeLegacyHosts(onFound: (RemoteAddress) -> Void) async {
        let hosts = wifiNeighbors()
        guard !hosts.isEmpty else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.9
        config.timeoutIntervalForResource = 1.4
        config.connectionProxyDictionary = [:]
        config.allowsCellularAccess = false
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        await withTaskGroup(of: RemoteAddress?.self) { group in
            var addresses = hosts.makeIterator()
            func schedule() {
                guard !Task.isCancelled, let host = addresses.next() else { return }
                group.addTask { await probe(host, session: session) }
            }
            for _ in 0..<min(hosts.count, 24) { schedule() }
            while let next = await group.next() {
                if let next, !Task.isCancelled { onFound(next) }
                schedule()
            }
        }
    }

    private static func probe(_ host: String, session: URLSession) async -> RemoteAddress? {
        let address = RemoteAddress(host: host, port: 8765, secure: false)
        guard !Task.isCancelled,
              let ping = URL(string: "http://\(address.label)/ping"),
              let page = URL(string: "http://\(address.label)/remote"),
              let (reply, status) = try? await session.data(from: ping),
              (status as? HTTPURLResponse)?.statusCode == 200,
              reply == Data("pong".utf8),
              let (remote, remoteStatus) = try? await session.data(from: page),
              (remoteStatus as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: remote, encoding: .utf8),
              html.contains("/ws?token="), html.contains("screenAck"), html.contains("screenKey") else { return nil }
        return address
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
