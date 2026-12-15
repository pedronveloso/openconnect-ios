import Foundation

enum MainlandChinaRouteStore {
    // Single dual-stack file so a refresh always takes both families from one revision.
    private static let source = URL(string: "https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china46.txt")!
    private static let cache = URL.cachesDirectory.appending(path: "MainlandChinaCIDRs.txt")

    static func tunnelPayload() throws -> Data {
        let data: Data
        if let cached = try? Data(contentsOf: cache),
           (try? MainlandChinaRoutes(data: cached)) != nil {
            data = cached
        } else {
            guard let bundled = Bundle.main.url(forResource: "MainlandChinaCIDRs", withExtension: "txt") else {
                throw MainlandChinaRoutes.InvalidList()
            }
            data = try Data(contentsOf: bundled)
            _ = try MainlandChinaRoutes(data: data)
        }
        return try (data as NSData).compressed(using: .lzfse) as Data
    }

    static func refresh() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(from: source)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url == source,
              response.expectedContentLength <= MainlandChinaRoutes.maximumBytes else {
            throw MainlandChinaRoutes.InvalidList()
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < MainlandChinaRoutes.maximumBytes else { throw MainlandChinaRoutes.InvalidList() }
            data.append(byte)
        }

        _ = try MainlandChinaRoutes(data: data)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: cache, options: .atomic)
    }
}
