import Darwin
import Foundation
import Network

enum RouteProbe {
    enum Outcome: String {
        case vpn, direct, unknown, unreachable
    }

    struct Result: Identifiable {
        let destination: String
        let remoteIP: String?
        let localIP: String?
        let outcome: Outcome

        var id: String { destination }

        var directRoute: SavedDirectRoute? {
            guard outcome == .vpn, let remoteIP, let route = MainlandChinaRoutes.serviceHostRoute(remoteIP) else { return nil }
            let hostname: String?
            if case .name(let name, _) = RouteProbe.host(destination), name.contains(".") {
                hostname = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            } else {
                hostname = nil
            }
            return SavedDirectRoute(address: route.address, hostname: hostname)
        }
    }

    static func host(_ value: String) -> NWEndpoint.Host? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("["), text.hasSuffix("]") {
            text = String(text.dropFirst().dropLast())
        }
        if let address = IPv4Address(text) { return .ipv4(address) }
        if let address = IPv6Address(text), !text.contains("%") { return .ipv6(address) }

        let hostname = text.hasSuffix(".") ? String(text.dropLast()) : text
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...253).contains(hostname.utf8.count),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                      label.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                          (97...122).contains($0) || $0 == 45 }
              }) else { return nil }
        return .name(text, nil)
    }

    static func run(_ destination: String, vpnAddresses: Set<Data>, port: NWEndpoint.Port = .https) async -> Result {
        guard let host = host(destination) else {
            return Result(destination: destination, remoteIP: nil, localIP: nil, outcome: .unknown)
        }
        let attempt = Attempt(destination: destination, host: host, port: port, vpnAddresses: vpnAddresses)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { attempt.start($0) }
        } onCancel: {
            attempt.cancel()
        }
    }

    static func run(_ destinations: [String], vpnAddresses: Set<Data>) async -> [Result] {
        await withTaskGroup(of: Result.self) { group in
            for destination in destinations {
                group.addTask { await run(destination, vpnAddresses: vpnAddresses) }
            }
            var observations: [String: Result] = [:]
            for await result in group { observations[result.destination] = result }
            return destinations.compactMap { observations[$0] }
        }
    }

    private static let mainlandHostnames: [String] = {
        guard let url = Bundle.main.url(forResource: "MainlandServiceHostnames", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let hostname = line.trimmingCharacters(in: .whitespaces)
            guard case .name = host(hostname) else { return nil }
            return hostname
        }
    }()

    static func resolveMainlandServices(saved: [SavedDirectRoute]) async -> Set<String> {
        let primary = MainlandChinaRoutes.presets.map(\.1)
        var seen = Set<String>()
        let hostnames = (primary + saved.compactMap(\.hostname) + mainlandHostnames).filter { seen.insert($0).inserted }
        return await withTaskGroup(of: (Int, Set<String>).self) { group in
            var answers: [Int: Set<String>] = [:]
            for (index, hostname) in hostnames.enumerated() {
                if Task.isCancelled { break }
                if index >= 8, let (index, resolved) = await group.next() { answers[index] = resolved }
                group.addTask {
                    let resolved = await withCheckedContinuation { continuation in
                        DispatchQueue.global(qos: .utility).async {
                            continuation.resume(returning: resolve(hostname))
                        }
                    }
                    return (index, resolved)
                }
            }
            for await (index, resolved) in group { answers[index] = resolved }
            // Keep the test endpoints and saved hosts ahead of the supplemental catalog.
            var addresses = Set<String>()
            for index in hostnames.indices {
                for address in (answers[index] ?? []).sorted() {
                    guard addresses.count < MainlandChinaRoutes.maximumServiceAddresses else { return addresses }
                    addresses.insert(address)
                }
            }
            return addresses
        }
    }

    private static func resolve(_ hostname: String) -> Set<String> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, "443", &hints, &list) == 0, let list else { return [] }
        defer { freeaddrinfo(list) }

        var addresses = Set<String>()
        var entry: UnsafeMutablePointer<addrinfo>? = list
        while let address = entry?.pointee {
            entry = address.ai_next
            guard let socket = address.ai_addr else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socket, address.ai_addrlen, &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0,
                  let route = MainlandChinaRoutes.serviceHostRoute(String(cString: buffer)) else { continue }
            addresses.insert(route.address)
        }
        return addresses
    }

    static func vpnAddresses(_ displayValue: String) -> Set<Data> {
        Set(displayValue.components(separatedBy: " · ").compactMap { address in
            guard let literal = address.split(separator: "/").first,
                  let host = host(String(literal)) else { return nil }
            return ipBytes(host)
        })
    }

    private static func ipBytes(_ host: NWEndpoint.Host) -> Data? {
        switch host {
        case .ipv4(let address): return address.rawValue
        case .ipv6(let address):
            let bytes = address.rawValue
            let mappedPrefix = Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff])
            return bytes.starts(with: mappedPrefix) ? Data(bytes.suffix(4)) : bytes
        default: return nil
        }
    }

    private static func numericAddress(_ endpoint: NWEndpoint?) -> (text: String, bytes: Data)? {
        guard case .hostPort(let host, _) = endpoint, let bytes = ipBytes(host) else { return nil }
        return ("\(host)", bytes)
    }

    private static func physicalAddresses(on path: NWPath) -> Set<Data> {
        let names = Set(path.availableInterfaces.filter {
            [.wifi, .cellular, .wiredEthernet].contains($0.type)
        }.map(\.name))
        guard !names.isEmpty else { return [] }

        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }

        var matches = Set<Data>()
        var current: UnsafeMutablePointer<ifaddrs>? = list
        while let interface = current?.pointee {
            current = interface.ifa_next
            guard names.contains(String(cString: interface.ifa_name)),
                  let address = interface.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer,
                              socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: buffer).split(separator: "%", maxSplits: 1)[0]
            if let host = host(String(text)), let bytes = ipBytes(host) { matches.insert(bytes) }
        }
        return matches
    }

    /// The connection, its timeout, and the continuation are all handled on one queue.
    private final class Attempt: @unchecked Sendable {
        private static let queue = DispatchQueue(label: "pnv-tunnel.route-probe", qos: .userInitiated)
        private let destination: String
        private let connection: NWConnection
        private let vpnAddresses: Set<Data>
        private var continuation: CheckedContinuation<Result, Never>?
        private var cancelled = false

        init(destination: String, host: NWEndpoint.Host, port: NWEndpoint.Port, vpnAddresses: Set<Data>) {
            self.destination = destination
            self.vpnAddresses = vpnAddresses
            connection = NWConnection(host: host, port: port, using: .tcp)
        }

        func start(_ continuation: CheckedContinuation<Result, Never>) {
            Self.queue.async { [self] in
                self.continuation = continuation
                guard !self.cancelled else { return self.finish(connected: false) }
                self.connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: self?.finish(connected: true)
                    case .failed, .cancelled: self?.finish(connected: false)
                    default: break
                    }
                }
                self.connection.start(queue: Self.queue)
                Self.queue.asyncAfter(deadline: .now() + 8) { self.finish(connected: false) }
            }
        }

        func cancel() {
            Self.queue.async {
                self.cancelled = true
                self.finish(connected: false)
            }
        }

        private func finish(connected: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            let path = connected ? connection.currentPath : nil
            let local = numericAddress(path?.localEndpoint)
            let remote = numericAddress(path?.remoteEndpoint)
            let outcome: Outcome
            if let local, vpnAddresses.contains(local.bytes) {
                outcome = .vpn
            } else if let path, let local, physicalAddresses(on: path).contains(local.bytes) {
                outcome = .direct
            } else {
                outcome = connected ? .unknown : .unreachable
            }
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(returning: Result(destination: destination, remoteIP: remote?.text,
                                                  localIP: local?.text, outcome: outcome))
        }
    }
}
