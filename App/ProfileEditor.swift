import SwiftUI
import UniformTypeIdentifiers

struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var vpn: VPNController
    @State var profile: VPNProfile
    let adding: Bool
    let save: (VPNProfile) -> Void

    @State private var advanced = false
    @State private var importing: Credential?
    @State private var showCredentialPicker = false
    @State private var confirmForget = false
    @State private var error: String?
    @State private var secretChanges: [String: String] = [:]

    private enum Credential: String, CaseIterable, Identifiable {
        case ca = "CA certificate"
        case certificate = "Client certificate"
        case key = "Private key"

        var id: Self { self }
        var suffix: String {
            switch self { case .ca: ".ca"; case .certificate: ".certificate"; case .key: ".key" }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    TextField("Profile name", text: $profile.name)
                    NavigationLink {
                        ServerPicker(profile: $profile)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Server")
                            if !profile.server.isEmpty {
                                Text(profile.server).foregroundStyle(.secondary)
                                Text(profile.location.isEmpty ? "Location not provided" : profile.location)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !adding, vpn.selectedID == profile.id, vpn.isConnected || vpn.isBusy {
                        Text("Server and routing changes apply on the next connection.").foregroundStyle(.secondary)
                    }
                    LabeledContent("VPN protocol", value: "Cisco AnyConnect")
                    credential(.ca)
                }

                Section("Sign-in") {
                    credential(.certificate)
                    credential(.key)
                    Toggle("TOTP software token", isOn: $profile.useTOTP)
                    if profile.useTOTP {
                        SecureField("Token secret", text: Binding(
                            get: { secretChanges[profile.tokenKey] ?? KeychainItem.read(profile.tokenKey) ?? "" },
                            set: { secretChanges[profile.tokenKey] = $0 }
                        ))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    }
                    Picker("Batch mode", selection: $profile.batch) {
                        ForEach(VPNProfile.Batch.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Disable credential caching", isOn: Binding(
                        get: { !profile.rememberCredentials }, set: { profile.rememberCredentials = !$0 }
                    ))
                    if !adding {
                        Button("Forget saved logins and certificates", role: .destructive) { confirmForget = true }
                    }
                }
                Section("Routing") { RoutingFields(routing: $profile.routing) }

                Section {
                    DisclosureGroup("Advanced", isExpanded: $advanced) {
                        Toggle("Use DTLS", isOn: $profile.advanced.dtls)
                        Toggle("Require PFS", isOn: $profile.advanced.pfs)
                        Toggle("Disable XML POST", isOn: $profile.advanced.legacyAuth)
                        TextField("Custom SNI", text: $profile.advanced.sni)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("DPD timeout (seconds)", text: $profile.advanced.dpd).keyboardType(.numberPad)
                        Picker("Reported OS", selection: $profile.advanced.reportedOS) {
                            Text("Automatic (iOS)").tag("")
                            Text("Android").tag("android")
                            Text("Linux (64-bit)").tag("linux-64")
                            Text("Windows").tag("win")
                            Text("macOS").tag("mac-intel")
                        }
                        TextField("Custom User-Agent", text: $profile.advanced.userAgent)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }

                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle(adding ? "Add profile" : profile.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: commit).disabled(!valid) }
            }
            .fileImporter(isPresented: $showCredentialPicker,
                          allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
                guard let selection = importing else { return }
                importing = nil
                do {
                    guard let url = try result.get().first else { return }
                    try importCredential(selection, from: url)
                } catch {
                    self.error = "Couldn’t import that file."
                }
            } onCancellation: { importing = nil }
            .confirmationDialog("Forget saved logins and certificates?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) {
                    profile.forget()
                    for kind in Credential.allCases {
                        let key = credentialKey(kind)
                        KeychainItem.delete(key)
                        secretChanges.removeValue(forKey: key)
                    }
                    secretChanges.removeValue(forKey: profile.tokenKey)
                }
            } message: {
                Text("Saved usernames, passwords, software tokens, and certificates are removed from this profile.")
            }
        }
    }

    private var valid: Bool {
        let dpd = profile.advanced.dpd
        return VPNProfile.address(profile.server) != nil && (!profile.routing.custom || profile.routing.routes != nil) &&
            (dpd.isEmpty || Int32(dpd).map { $0 > 0 } == true)
    }

    private func credentialKey(_ kind: Credential) -> String { profile.id.uuidString + kind.suffix }

    private func credential(_ kind: Credential) -> some View {
        let key = credentialKey(kind)
        let value = secretChanges[key] ?? KeychainItem.read(key) ?? ""
        return Menu {
            Button("Import from Files") { importing = kind; showCredentialPicker = true }
            if !value.isEmpty { Button("Remove", role: .destructive) { secretChanges[key] = "" } }
        } label: {
            LabeledContent(kind.rawValue, value: value.isEmpty ? "Not set" : "Imported")
        }
    }

    private func importCredential(_ kind: Credential, from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 131_073), !data.isEmpty, data.count <= 131_072 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        secretChanges[credentialKey(kind)] = data.base64EncodedString()
        error = nil
    }

    private func commit() {
        guard let address = VPNProfile.address(profile.server) else { return }
        profile.server = address
        if let server = profile.serverList?.servers.first(where: { $0.address == address }), profile.selectedFromList {
            if profile.location != server.location, !profile.location.isEmpty { profile.serverLocations[address] = profile.location }
            else { profile.serverLocations.removeValue(forKey: address) }
        }
        profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.name.isEmpty { profile.name = URL(string: address)?.host() ?? address }
        for (key, value) in secretChanges where !value.isEmpty {
            guard KeychainItem.save(value, as: key) else {
                error = "Couldn’t save a credential to the Keychain."
                return
            }
        }
        for (key, value) in secretChanges where value.isEmpty { KeychainItem.delete(key) }
        if !profile.rememberCredentials { KeychainItem.delete(profile.credentialKey) }
        save(profile)
        dismiss()
    }
}

struct RoutingEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var profile: VPNProfile
    let save: (VPNProfile) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    RoutingFields(routing: $profile.routing)
                } footer: {
                    Text("Changes apply on the next connection.")
                }
            }
            .navigationTitle("Routing")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(profile); dismiss() }
                        .disabled(profile.routing.custom && profile.routing.routes == nil)
                }
            }
        }
    }
}

private struct RoutingFields: View {
    @Binding var routing: VPNProfile.Routing
    var body: some View {
        Picker("Routes", selection: $routing.custom) {
            Text("Automatic").tag(false)
            Text("Selected networks").tag(true)
        }
        if routing.custom {
            TextField("Route networks", text: $routing.networks, prompt: Text("10.15.0.0/16, fd00::/64"), axis: .vertical)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            if routing.routes == nil {
                Text("Enter at least one valid IP address or subnet.").font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("DNS uses VPN", isOn: $routing.vpnDNS)
        }
    }
}

private struct ServerPicker: View {
    @Binding var profile: VPNProfile
    @State private var list: VPNServerList?
    @State private var urlText = ""
    @State private var showFiles = false
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("Enter server address") {
                TextField("Hostname, IP address or URL", text: Binding(
                    get: { profile.server }, set: {
                        profile.server = $0
                        profile.selectedFromList = false
                    }
                ))
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("Location", text: $profile.location)
                if !profile.server.isEmpty, VPNProfile.address(profile.server) == nil {
                    Text("Use a hostname or IP address, with an optional port and group path.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Built-in providers") {
                provider("CyberFly", detail: "Uses a relay. Preferred from within China.", direct: false)
                provider("CyberFly (Direct)", detail: "No relay. Usually faster outside China.", direct: true)
            }
            Section("Import server list") {
                Button("Choose XML file") { showFiles = true }
                TextField("HTTPS URL", text: $urlText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button("Preview servers") {
                    guard let url = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
                    load(url, refresh: false)
                }
                .disabled(loading || !urlText.lowercased().hasPrefix("https://"))
            }
            if let visible = list ?? profile.serverList {
                Section(list == nil ? "Saved servers" : "Preview servers") {
                    if profile.selectedFromList, list == nil,
                       !visible.servers.contains(where: { $0.address == VPNProfile.address(profile.server) }) {
                        Text("Selected server is missing from the list").foregroundStyle(.secondary)
                    }
                    ForEach(visible.servers) { server in
                        Button {
                            if profile.name.isEmpty { profile.name = server.name }
                            profile.server = server.address
                            profile.location = profile.serverLocations[server.address] ?? server.location
                            profile.serverList = visible
                            profile.selectedFromList = true
                            list = nil
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(server.name)
                                Text(server.address).font(.footnote).foregroundStyle(.secondary)
                                if !server.location.isEmpty { Text(server.location).font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    if let url = visible.source, list == nil {
                        Button("Refresh server list") { load(url, refresh: true) }.disabled(loading)
                    } else if list == nil { Button("Reimport XML file") { showFiles = true } }
                }
            }
            if loading { Section { ProgressView("Loading servers…") } }
            if let error { Section { Text(error).foregroundStyle(.red) } }
        }
        .navigationTitle("Choose a server")
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.xml]) { result in
            do { list = try ServerLists.file(result.get()); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    private func provider(_ title: String, detail: String, direct: Bool) -> some View {
        Button {
            do { list = try ServerLists.bundled(direct: direct); error = nil }
            catch { self.error = error.localizedDescription }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .disabled(loading)
    }

    private func load(_ url: URL, refresh: Bool) {
        loading = true
        error = nil
        Task {
            defer { loading = false }
            do {
                let updated = try await ServerLists.download(url)
                if refresh {
                    profile.serverList = updated
                    if profile.selectedFromList,
                       let current = updated.servers.first(where: { $0.address == VPNProfile.address(profile.server) }) {
                        profile.location = profile.serverLocations[current.address] ?? current.location
                    }
                } else {
                    list = updated
                }
            } catch {
                self.error = refresh ? "Couldn’t refresh the server list. The saved list is still available." : error.localizedDescription
            }
        }
    }
}
