import Foundation
import Network

struct RemoteAddress: Codable, Hashable {
    let host: String
    let port: Int
    let secure: Bool

    static func parse(_ input: String) -> (address: Self, token: String?)? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              let parts = URLComponents(string: value.contains("://") ? value : "http://" + value),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = parts.host, !rawHost.isEmpty, parts.user == nil, parts.password == nil,
              parts.path.isEmpty || parts.path == "/" || parts.path == "/remote" else { return nil }
        let secure = scheme == "https"
        let port = parts.port ?? (secure ? 8766 : 8765)
        guard (1...65535).contains(port) else { return nil }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !host.isEmpty else { return nil }
        let address = Self(host: host, port: port, secure: secure)
        return (address, parts.queryItems?.first { $0.name == "token" }?.value)
    }

    var label: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    func socketURL() -> URL? {
        var parts = URLComponents(string: "\(secure ? "wss" : "ws")://\(label)")
        parts?.path = "/ws"
        return parts?.url
    }
}

final class RemoteTransport {
    var onMessage: ((Data, Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    private let connection: NWConnection
    private var stopped = false

    init?(address: RemoteAddress, token: String) {
        guard let url = address.socketURL() else { return nil }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let tls = address.secure ? NWProtocolTLS.Options() : nil
        if let tls {
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, address.host)
        }
        let parameters = NWParameters(tls: tls, tcp: tcp)
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = 6 * 1024 * 1024
        webSocket.setAdditionalHeaders([("Authorization", "Bearer " + token)])
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        connection = NWConnection(to: .url(url), using: parameters)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready: self.receive()
            case .failed(let error): self.fail(error.localizedDescription)
            default: break
            }
        }
        connection.start(queue: .main)
    }

    func stop() {
        stopped = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    func send(_ message: [String: Any], completion: ((Bool) -> Void)? = nil) {
        guard !stopped, let data = try? JSONSerialization.data(withJSONObject: message) else {
            completion?(false)
            return
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "remote", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            completion?(error == nil && self?.stopped == false)
            if let error { self?.fail(error.localizedDescription) }
        })
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, !self.stopped else { return }
            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                switch metadata.opcode {
                case .text, .binary:
                    if let data { self.onMessage?(data, metadata.opcode == .binary) }
                case .close:
                    self.fail("电脑已关闭连接")
                    return
                default: break
                }
            }
            if let error { self.fail(error.localizedDescription); return }
            self.receive()
        }
    }

    private func fail(_ reason: String) {
        guard !stopped else { return }
        stop()
        onFailure?(reason)
    }
}
