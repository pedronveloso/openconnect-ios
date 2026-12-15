import SwiftUI

struct ActivityView: View {
    @AppStorage("logTimestamp") private var timestamp = "Time only"
    @State private var lines: [String] = []
    @State private var query = ""
    @State private var filter = "All"
    @State private var confirmClear = false

    private var results: [Int] {
        lines.indices.filter { index in
            let line = lines[index]
            return (query.isEmpty || line.localizedCaseInsensitiveContains(query)) &&
                (filter == "All" || line.contains(" Error · "))
        }
    }

    var body: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                Picker("Log filter", selection: $filter) {
                    Text("All").tag("All")
                    Text("Errors").tag("Errors")
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                if results.isEmpty {
                    ContentUnavailableView(lines.isEmpty ? "The log is empty" : "No lines match",
                                           systemImage: "list.bullet.rectangle")
                } else {
                    List(results, id: \.self) { index in
                        Text(formatted(lines[index]))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(lines[index].contains(" Error · ") ? .red : .primary)
                            .textSelection(.enabled)
                            .contextMenu {
                                Button("Copy line", systemImage: "doc.on.doc") {
                                    UIPasteboard.general.string = formatted(lines[index])
                                }
                            }
                    }
                    .listStyle(.plain)
                    Button("Jump to latest", systemImage: "arrow.down.to.line") {
                        if let last = results.last { scroll.scrollTo(last, anchor: .bottom) }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .navigationTitle("Log")
        .searchable(text: $query, prompt: "Search the log")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Log options", systemImage: "ellipsis") {
                    Button("Copy all", systemImage: "doc.on.doc") { UIPasteboard.general.string = export }
                    ShareLink(item: export) { Label("Share", systemImage: "square.and.arrow.up") }
                    Button("Clear log", systemImage: "trash", role: .destructive) { confirmClear = true }
                }
            }
        }
        .confirmationDialog("Clear log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { ActivityLog.clear(); lines = [] }
        }
        .task {
            while !Task.isCancelled {
                lines = ActivityLog.read()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var export: String { lines.map(formatted).joined(separator: "\n") }

    private func formatted(_ line: String) -> String {
        let pieces = line.split(separator: " ", maxSplits: 1)
        guard pieces.count == 2, let date = try? Date(String(pieces[0]), strategy: .iso8601) else { return line }
        switch timestamp {
        case "No timestamp": return String(pieces[1])
        case "Date + time": return date.formatted(date: .abbreviated, time: .standard) + "  " + pieces[1]
        default: return date.formatted(date: .omitted, time: .standard) + "  " + pieces[1]
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var vpn: VPNController
    @AppStorage("logTimestamp") private var timestamp = "Time only"
    @AppStorage("verboseDiagnostics") private var verbose = false
    @State private var wifi = ""

    var body: some View {
        Form {
            Section {
                Toggle("Stay Connected", isOn: $vpn.stayConnected)
                if !vpn.stayConnected {
                    ForEach(vpn.autoNetworks, id: \.self) { Text($0) }
                        .onDelete(perform: vpn.removeAutoNetworks)
                    Button("Add current Wi-Fi") {
                        Task { if let ssid = await vpn.currentWiFi() { vpn.addAutoNetwork(ssid) } }
                    }
                    HStack {
                        TextField("Wi-Fi name", text: $wifi).autocorrectionDisabled()
                        Button("Add") { vpn.addAutoNetwork(wifi); wifi = "" }
                            .disabled(wifi.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            } header: {
                Text("Connection")
            } footer: {
                Text("Reconnects an existing session after network changes. A new sign-in requires opening the app.")
            }
            Section("Log") {
                Picker("Timestamp format", selection: $timestamp) {
                    Text("Time only").tag("Time only")
                    Text("Date + time").tag("Date + time")
                    Text("No timestamp").tag("No timestamp")
                }
                Toggle("Detailed connection diagnostics", isOn: $verbose)
                    .onChange(of: verbose, initial: true) { _, enabled in
                        KeychainItem.save(enabled ? "1" : "0", as: "verbose-diagnostics")
                    }
            }
        }
        .navigationTitle("Settings")
    }
}

struct AboutView: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.largeTitle)
                        .foregroundStyle(Color.vpnTint)
                        .accessibilityHidden(true)
                    Text(AppConfig.displayName)
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("Made by Pedro Veloso")
                        .font(.headline)
                    Text("made in 温州")
                        .foregroundStyle(.secondary)
                    Text("for my friend's, J&S 🐮")
                        .font(.body.italic())
                        .padding(.top, 4)
                    Text("Independent VPN client for Cisco AnyConnect gateways. Built with OpenConnect.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    Text(AppConfig.versionDescription)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            }

            Section {
                Link(destination: URL(string: "https://tunnel.pnvdigital.com/privacy/")!) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
                NavigationLink {
                    CreditsView()
                } label: {
                    Label("Credits & Licenses", systemImage: "doc.text")
                }
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CreditsView: View {
    var body: some View {
        List {
            Section("Previous work") {
                credit("ConnectAnytime for iOS", detail: "Original iOS app by muunkk · MIT",
                       url: "https://github.com/muunkk/connectanytime-ios")
                credit("ICS OpenConnect", detail: "Original Android client by Kevin Cernekee and contributors",
                       url: "https://gitlab.com/openconnect/ics-openconnect")
                credit("OpenVPN for Android", detail: "Earlier work by Arne Schwabe used by ICS OpenConnect",
                       url: "https://github.com/schwabe/ics-openvpn")
            }
            Section("Libraries and licenses") {
                credit("OpenConnect", detail: "David Woodhouse and contributors · LGPL-2.1",
                       url: "https://gitlab.com/openconnect/openconnect")
                credit("OpenSSL", detail: "The OpenSSL Project and contributors · Apache-2.0",
                       url: "https://github.com/openssl/openssl")
                NavigationLink("License notices") {
                    LicenseNoticesView()
                }
            }
        }
        .navigationTitle("Credits & Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func credit(_ title: String, detail: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Image(systemName: "arrow.up.right")
                    .font(.footnote)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct LicenseNoticesView: View {
    private let notices = [
        ("ConnectAnytime · MIT", "ConnectAnytime-MIT"),
        ("OpenConnect · LGPL-2.1", "OpenConnect-LGPL-2.1"),
        ("OpenSSL · Apache-2.0", "OpenSSL-Apache-2.0"),
        ("China Operator IP · MIT", "China-Operator-IP-MIT"),
        ("V2Fly Domain List Community · MIT", "V2Fly-Domain-List-MIT"),
    ]

    var body: some View {
        List(notices, id: \.1) { notice in
            NavigationLink(notice.0) {
                ScrollView {
                    Text(verbatim: licenseText(notice.1))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle(notice.0)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .navigationTitle("License Notices")
    }

    private func licenseText(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "License notice unavailable."
        }
        return text
    }
}

#Preview("About") {
    NavigationStack { AboutView() }
        .tint(.vpnTint)
}

#Preview("Credits & Licenses") {
    NavigationStack { CreditsView() }
        .tint(.vpnTint)
}
