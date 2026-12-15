import Foundation
import Network

/// Validates the same CIDR payload in the app and in the packet tunnel.
struct MainlandChinaRoutes {
    static let configurationKey = "mainlandChinaRoutes"
    static let maximumBytes = 256 * 1024
    static let presets = [
        ("WeChat", "szshort.weixin.qq.com"),
        ("Alipay", "mobilegw.alipay.com"),
        ("DiDi", "www.didichuxing.com"),
        ("Taobao", "m.taobao.com"),
        ("Douyin", "aweme.snssdk.com"),
        ("Amap (Gaode)", "restapi.amap.com"),
        ("Pinduoduo", "mobile.yangkeduo.com"),
        ("JD.com", "api.m.jd.com"),
        ("QQ", "im.qq.com"),
        ("Meituan", "api.mobile.meituan.com"),
    ]

    static let maximumServiceAddresses = 256

    /// Exact, public unicast routes only. The resolver can also return private,
    /// special-purpose, or synthetic addresses which must keep their normal route.
    static func serviceHostRoute(_ literal: String) -> VPNSubnet? {
        if let ipv4 = IPv4Address(literal) {
            let bytes = Array(ipv4.rawValue)
            let first = bytes[0], second = bytes[1], third = bytes[2]
            guard (1...223).contains(first), first != 10, first != 127,
                  !(first == 100 && (64...127).contains(second)),
                  !(first == 169 && second == 254),
                  !(first == 172 && (16...31).contains(second)),
                  !(first == 192 && (second == 168 || (second == 0 && [0, 2].contains(third)))),
                  !(first == 198 && ([18, 19].contains(second) || (second == 51 && third == 100))),
                  !(first == 203 && second == 0 && third == 113) else { return nil }
            return VPNSubnet("\(ipv4)")
        }
        if let ipv6 = IPv6Address(literal), !literal.contains("%") {
            let bytes = Array(ipv6.rawValue)
            guard (0x20...0x3f).contains(bytes[0]),
                  !bytes.starts(with: [0x20, 0x01, 0x0d, 0xb8]),
                  !bytes.starts(with: [0x20, 0x01, 0x00]),
                  !bytes.starts(with: [0x20, 0x02]),
                  !(bytes[0] == 0x3f && bytes[1] == 0xff && bytes[2] < 0x10) else { return nil }
            return VPNSubnet("\(ipv6)")
        }
        return nil
    }

    // Individual endpoints observed by Test routes. Shared CDN ranges stay outside this list.
    private static let serviceExceptions = [
        "205.204.122.81/32", // Alipay
        "155.102.4.43/32",   // Taobao
        "43.109.70.196/32",  // Douyin
        "163.171.109.188/32", // JD.com
        "103.107.90.239/32",  // JD.com
        "43.174.196.149/32", // QQ
        "43.174.218.82/32",  // Meituan
    ].compactMap(VPNSubnet.init)
    let ipv4: [VPNSubnet]
    let ipv6: [VPNSubnet]

    init(data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes,
              let text = String(data: data, encoding: .utf8) else { throw InvalidList() }
        var addresses = Set<VPNSubnet>()
        var v4: [VPNSubnet] = []
        var v6: [VPNSubnet] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let cidr = line.trimmingCharacters(in: .whitespaces)
            guard !cidr.isEmpty, !cidr.hasPrefix("#") else { continue }
            guard cidr.contains("/"), let subnet = VPNSubnet(cidr),
                  subnet.prefix >= (subnet.ipv6 ? 12 : 8) else { throw InvalidList() }
            guard addresses.insert(subnet).inserted else { continue }
            if subnet.ipv6 { v6.append(subnet) } else { v4.append(subnet) }
        }
        guard !v4.isEmpty, !v6.isEmpty else { throw InvalidList() }
        ipv4 = v4 + Self.serviceExceptions.filter { !addresses.contains($0) }
        ipv6 = v6
    }

    struct InvalidList: LocalizedError {
        var errorDescription: String? { "The mainland China route list is missing or invalid." }
    }
}

/// A user-approved exclusion. Only exact public IPs are installed at tunnel start.
struct SavedDirectRoute: Codable, Hashable, Identifiable {
    let address: String
    let hostname: String?

    var id: Self { self }

    private static func account(_ profileID: UUID) -> String {
        "profile.\(profileID.uuidString).direct-routes"
    }

    static func load(profileID: UUID) throws -> [Self] {
        guard let json = try KeychainItem.readChecked(account(profileID)) else { return [] }
        return try JSONDecoder().decode([Self].self, from: Data(json.utf8))
    }

    static func save(_ routes: [Self], profileID: UUID) throws {
        guard KeychainItem.encode(routes, as: account(profileID)) else { throw StorageError() }
    }

    static func forget(profileID: UUID) {
        KeychainItem.delete(account(profileID))
    }

    struct StorageError: LocalizedError {
        var errorDescription: String? { "Couldn’t save the direct routes. Try again." }
    }
}
