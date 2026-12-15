import Darwin
import Foundation

struct VPNProfile: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var server = ""
    var location = ""
    var serverList: VPNServerList?
    var selectedFromList = false
    var serverLocations: [String: String] = [:]
    var routing = Routing()
    var advanced = Advanced()
    var batch = Batch.interactive
    var rememberCredentials = true
    var useTOTP = false

    enum Batch: String, Codable, CaseIterable {
        case interactive = "Disabled"
        case missing = "Prompt for empty fields only"
        case silent = "Never prompt for credentials"
    }

    struct Advanced: Codable, Hashable {
        var dtls = true
        var pfs = false
        var legacyAuth = false
        var sni = ""
        var dpd = ""
        var reportedOS = ""
        var userAgent = ""
    }

    struct Routing: Codable, Hashable {
        enum Mode: CaseIterable, Hashable {
            case automatic, selectedNetworks, mainlandChinaDirect
        }

        var custom = false
        var networks = ""
        var vpnDNS = true
        // Optional so profiles saved before the preset can still be decoded.
        private var mainlandChinaDirect: Bool?

        init(custom: Bool = false, networks: String = "", vpnDNS: Bool = true) {
            self.custom = custom
            self.networks = networks
            self.vpnDNS = vpnDNS
        }

        var mode: Mode {
            get {
                if mainlandChinaDirect == true { return .mainlandChinaDirect }
                return custom ? .selectedNetworks : .automatic
            }
            set {
                custom = newValue == .selectedNetworks
                mainlandChinaDirect = newValue == .mainlandChinaDirect ? true : nil
            }
        }

        var isValid: Bool { mode != .selectedNetworks || routes != nil }

        var routes: [VPNSubnet]? {
            let entries = networks.split(whereSeparator: { $0 == "," || $0.isWhitespace })
            let routes = entries.compactMap { VPNSubnet(String($0)) }
            return routes.count == entries.count && !routes.isEmpty ? routes : nil
        }

        var summary: String {
            if mode == .mainlandChinaDirect { return "Custom routing" }
            guard custom, let routes else { return "Use routes from the VPN server" }
            return "\(routes.count) \(routes.count == 1 ? "network" : "networks") use the VPN"
        }
    }

    static func address(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint: String
        if let subnet = VPNSubnet(value), subnet.ipv6, !value.contains("/") {
            endpoint = "https://[" + value + "]"
        } else {
            endpoint = value.contains("://") ? value : "https://" + value
        }
        guard let url = URLComponents(string: endpoint),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil, url.query == nil,
              !value.contains(where: \.isWhitespace),
              url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return url.string
    }

    var credentialKey: String { "profile.\(id).credentials" }
    var pinKey: String { "profile.\(id).certificate" }
    var tokenKey: String { "profile.\(id).token" }

    func forget() {
        for key in [credentialKey, pinKey, tokenKey] { KeychainItem.delete(key) }
        SavedSessionItem.clear(for: id)
        SavedDirectRoute.forget(profileID: id)
    }
}

struct VPNSubnet: Hashable {
    let address: String
    let prefix: Int
    let ipv6: Bool

    init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let host = parts.first, !host.isEmpty else { return nil }
        ipv6 = host.contains(":")
        let maximum = ipv6 ? 128 : 32
        guard let prefix = parts.count == 1 ? maximum : Int(parts[1]), (0...maximum).contains(prefix) else { return nil }
        self.prefix = prefix
        let family = ipv6 ? AF_INET6 : AF_INET
        let length = ipv6 ? 16 : 4
        var bytes = [UInt8](repeating: 0, count: length)
        guard String(host).withCString({ source in
            bytes.withUnsafeMutableBytes { inet_pton(family, source, $0.baseAddress) }
        }) == 1 else { return nil }
        for index in bytes.indices {
            let bits = min(8, max(0, prefix - index * 8))
            bytes[index] &= UInt8(truncatingIfNeeded: 0xff << (8 - bits))
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard bytes.withUnsafeBytes({ inet_ntop(family, $0.baseAddress, &buffer, socklen_t(buffer.count)) }) != nil else { return nil }
        address = String(cString: buffer)
    }
}

struct VPNServer: Codable, Hashable, Identifiable {
    var name: String
    var address: String
    var location: String = ""
    var id: String { address }
}

struct VPNServerList: Codable, Hashable {
    var source: URL?
    var servers: [VPNServer]
}

struct SavedCredentials: Codable {
    var username = ""
    var password = ""
    var groups: [String: String] = [:]
}

struct TunnelPrompt: Codable, Identifiable, Equatable {
    struct Field: Codable, Identifiable, Equatable {
        struct Choice: Codable, Identifiable, Equatable {
            var id: String
            var label: String
        }
        enum Kind: String, Codable { case text, password, choice }
        var id: String
        var label: String
        var kind: Kind
        var value = ""
        var choices: [Choice] = []
    }

    var id = UUID()
    var title: String
    var banner: String?
    var message: String?
    var error: String?
    var fields: [Field] = []
    var fingerprint: String?
}

struct TunnelReply: Codable {
    let id: UUID
    var fields: [String: String] = [:]
    var savePassword = false
    var trust: String?
}

struct TunnelSnapshot: Codable {
    var address: String
    var connectedAt: Date
    var received: UInt64 = 0
    var sent: UInt64 = 0
    var protectedRouteAddresses: [String]?
}

enum TunnelMessage: Codable {
    case status
    case answer(TunnelReply)
    case updateMainlandServiceRoutes(profileID: UUID, connectedAt: Date, addresses: [String]?)
}

struct TunnelState: Codable {
    var prompt: TunnelPrompt?
    var snapshot: TunnelSnapshot?
}

extension KeychainItem {
    static func decode<T: Decodable>(_ type: T.Type, from account: String) -> T? {
        read(account).flatMap { try? JSONDecoder().decode(type, from: Data($0.utf8)) }
    }

    @discardableResult
    static func encode<T: Encodable>(_ value: T, as account: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value),
              let encoded = String(data: data, encoding: .utf8) else { return false }
        return save(encoded, as: account)
    }
}
