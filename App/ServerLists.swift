import Foundation

enum ServerLists {
    private static let limit = 256 * 1024

    static func source(direct: Bool) -> URL {
        URL(string: "https://download.cyberfly.org/" + (direct ? "profile-direct.xml" : "profile.xml"))!
    }

    static func bundled(direct: Bool) throws -> VPNServerList {
        let source = source(direct: direct)
        guard let file = Bundle.main.url(forResource: source.deletingPathExtension().lastPathComponent,
                                         withExtension: "xml") else { throw InvalidList() }
        return try parse(Data(contentsOf: file), source: source)
    }

    static func file(_ url: URL) throws -> VPNServerList {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try parse(file.read(upToCount: limit + 1) ?? Data(), source: nil)
    }

    static func download(_ url: URL) async throws -> VPNServerList {
        guard secure(url) else { throw InvalidList() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: Redirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (stream, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              secure(http.url), http.expectedContentLength <= limit else { throw InvalidList() }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw InvalidList() }
            data.append(byte)
        }
        return try parse(data, source: url)
    }

    private static func secure(_ url: URL?) -> Bool {
        url?.scheme?.lowercased() == "https" && url?.host != nil && url?.user == nil &&
            url?.password == nil && url?.fragment == nil
    }

    static func parse(_ data: Data, source: URL?) throws -> VPNServerList {
        guard data.count <= limit,
              let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw InvalidList() }
        let parser = XMLParser(data: data)
        let reader = Reader()
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), !reader.servers.isEmpty else { throw InvalidList() }
        let servers = reader.servers.map { server in
            var result = server
            if result.location.isEmpty, source == self.source(direct: false) {
                let pieces = server.name.split(separator: "-", maxSplits: 2)
                if pieces.count == 3, pieces[0].count == 2 { result.location = String(pieces[2]) }
            } else if result.location.isEmpty, source == self.source(direct: true) {
                if let last = server.name.last, "ABC".contains(last) { result.location = String(server.name.dropLast()) }
            }
            return result
        }
        return VPNServerList(source: source, servers: servers)
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(ServerLists.secure(request.url) ? request : nil)
        }
    }

    private struct InvalidList: LocalizedError {
        var errorDescription: String? { "Couldn’t load the server list. Check the XML file or HTTPS URL." }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        private let names: Set<String> = ["HostName", "HostAddress", "UserGroup", "Country", "Region", "City"]
        var servers: [VPNServer] = []
        private var fields: [String: String] = [:]
        private var path: [String] = []
        private var seenList = false

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            path.append(elementName)
            if path.count == 1, !["AnyConnectProfile", "ServerList"].contains(elementName) { parser.abortParsing() }
            if path == ["ServerList"] || path == ["AnyConnectProfile", "ServerList"] {
                guard !seenList else { parser.abortParsing(); return }
                seenList = true
            }
            if path.suffix(2).elementsEqual(["ServerList", "HostEntry"]) { fields = [:] }
            if path.count >= 4, path.dropLast().suffix(3).elementsEqual(["ServerList", "HostEntry", path[path.count - 2]]) {
                parser.abortParsing()
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard let name = path.last, names.contains(name),
                  path.dropLast().suffix(2).elementsEqual(["ServerList", "HostEntry"]) else { return }
            fields[name, default: ""] += string
            if fields[name, default: ""].count > 2048 { parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            defer { path.removeLast() }
            guard path == ["AnyConnectProfile", "ServerList", "HostEntry"] ||
                    path == ["ServerList", "HostEntry"] else { return }
            let entry = fields.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let name = entry["HostName"], !name.isEmpty,
                  let address = entry["HostAddress"].flatMap(VPNProfile.address),
                  var url = URLComponents(string: address), servers.count < 512 else { parser.abortParsing(); return }
            if url.path.isEmpty || url.path == "/", let group = entry["UserGroup"], !group.isEmpty {
                url.path = "/" + group.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            guard let resolved = url.string else { parser.abortParsing(); return }
            let location = [entry["City"], entry["Region"] ?? entry["Country"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            if !servers.contains(where: { $0.address == resolved }) {
                servers.append(VPNServer(name: name, address: resolved, location: location))
            }
        }
    }
}
