import NetworkExtension
import SwiftUI

extension Color {
    static let vpnTint = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.35, green: 0.84, blue: 0.97, alpha: 1)
            : UIColor(red: 0, green: 0.40, blue: 0.49, alpha: 1)
    })
}

struct ContentView: View {
    @EnvironmentObject private var vpn: VPNController
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: Editor?
    @State private var confirmation: Confirmation?
    @State private var navigation: [Destination] = []

    private enum Destination: Hashable { case settings, about }

    private enum Editor: Identifiable {
        case add, profile(VPNProfile), routing(VPNProfile)
        var id: String {
            switch self {
            case .add: "add"
            case .profile(let profile): "profile-\(profile.id)"
            case .routing(let profile): "routing-\(profile.id)"
            }
        }
    }

    private enum Confirmation: Identifiable {
        case delete(VPNProfile), switchTo(VPNProfile)
        var id: UUID { profile.id }
        var profile: VPNProfile {
            switch self { case .delete(let profile), .switchTo(let profile): profile }
        }
        var title: String {
            switch self { case .delete: "Delete \(profile.name)?"; case .switchTo: "Switch to \(profile.name)?" }
        }
    }

    var body: some View {
        NavigationStack(path: $navigation) {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        connection.id("connection")
                        if let profile = vpn.selected {
                            Button { sheet = .routing(profile) } label: {
                                row("Routing", detail: profile.routing.summary, icon: "point.topleft.down.to.point.bottomright.curvepath", trailing: "chevron.right")
                            }
                            .buttonStyle(.plain)
                            section("Profiles") {
                                ForEach(vpn.profiles) { profileRow($0) }
                            }
                        }
                        section("Network checks") {
                            NavigationLink {
                                RouteTestView()
                            } label: {
                                networkCheckLabel("Test routes")
                            }
                            Link(destination: URL(string: "https://www.whatismyip.com/")!) {
                                networkCheckLabel("Check IP and location")
                            }
                            Link(destination: URL(string: "https://speed.cloudflare.com/")!) {
                                networkCheckLabel("Run speed test")
                            }
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: vpn.prompt?.id) { _, id in
                    if id != nil { scroll.scrollTo("connection", anchor: .top) }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(AppConfig.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Add profile", systemImage: "plus") { sheet = .add }
                    NavigationLink { ActivityView() } label: { Label("Log", systemImage: "line.3.horizontal.decrease") }
                    Menu("More options", systemImage: "ellipsis") {
                        Button("Settings") { navigation.append(.settings) }
                        Button("About") { navigation.append(.about) }
                    }
                }
            }
            .navigationDestination(for: Destination.self) { destination in
                switch destination {
                case .settings: SettingsView()
                case .about: AboutView()
                }
            }
            .sheet(item: $sheet) { editor in
                switch editor {
                case .add: ProfileEditor(profile: VPNProfile(), adding: true, save: vpn.save)
                case .profile(let profile): ProfileEditor(profile: profile, adding: false, save: vpn.save)
                case .routing(let profile): RoutingEditor(profile: profile, save: vpn.save)
                }
            }
            .alert(item: $confirmation) { action in
                switch action {
                case .delete(let profile):
                    Alert(title: Text(action.title), message: Text("The profile and its saved login are removed from this phone."),
                          primaryButton: .destructive(Text("Delete")) { vpn.delete(profile) }, secondaryButton: .cancel())
                case .switchTo(let profile):
                    Alert(title: Text(action.title), message: Text("The current VPN connection will be closed first."),
                          primaryButton: .default(Text("Switch")) { Task { await vpn.connect(to: profile) } },
                          secondaryButton: .cancel())
                }
            }
        }
        .tint(.vpnTint)
        .sheet(isPresented: $vpn.showsPrivacyDisclosure) {
            NavigationStack {
                PrivacyPolicyView()
                    .safeAreaInset(edge: .bottom) {
                        Button("Continue to Connect") {
                            Task { await vpn.acceptPrivacyDisclosure() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!PrivacyPolicyView.isAvailable)
                        .controlSize(.large)
                        .padding()
                        .frame(maxWidth: .infinity)
                        .background(.regularMaterial)
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { vpn.showsPrivacyDisclosure = false }
                        }
                    }
            }
        }
        .task { await vpn.load(); await handleQuickStart() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                vpn.refresh()
                Task { await handleQuickStart() }
            }
        }
    }

    private func handleQuickStart() async {
        guard KeychainItem.read("open-for-login") != nil else { return }
        KeychainItem.delete("open-for-login")
        await vpn.connect()
    }

    @ViewBuilder private var connection: some View {
        if let prompt = vpn.prompt {
            VPNAuthenticationCard(prompt: prompt)
        } else if let profile = vpn.selected {
            statusCard((vpn.isConnected || vpn.status == .reasserting) ? vpn.activeProfile ?? profile : profile)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "shield").font(.largeTitle)
                Text("No profiles yet").font(.title2.bold())
                Text("Add your VPN server to get started.")
                    .foregroundStyle(.secondary)
                action("Add profile") { sheet = .add }
            }
            .frame(maxWidth: .infinity)
            .padding(24)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26))
        }
    }

    private func statusCard(_ profile: VPNProfile) -> some View {
        let connected = vpn.isConnected
        let reconnecting = vpn.status == .reasserting
        let busy = vpn.isBusy
        let failure = busy || connected ? nil : vpn.lastError
        let title = connected ? "Connected" : reconnecting ? "Reconnecting…" :
            vpn.status == .disconnecting ? "Disconnecting…" : busy ? "Connecting…" :
            failure == nil ? "Not connected" : "Connection failed"
        let icon = connected ? "checkmark.circle" : busy ? "shield.lefthalf.filled" : failure == nil ? "shield" : "exclamationmark.triangle"
        let color: Color = connected ? .green : busy ? .orange : failure == nil ? .vpnTint : .red
        return VStack(spacing: 14) {
            Label(title, systemImage: icon).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(profile.name).foregroundStyle(.secondary)
            if (connected || reconnecting), let sample = vpn.snapshot {
                Label { Text(sample.connectedAt, style: .timer).monospacedDigit() } icon: { Image(systemName: "clock") }
                    .font(.largeTitle.bold()).accessibilityLabel("Connected for")
                ViewThatFits(in: .horizontal) {
                    HStack {
                        traffic("Downloaded", icon: "arrow.down", bytes: sample.received, rate: vpn.rates.received)
                        traffic("Uploaded", icon: "arrow.up", bytes: sample.sent, rate: vpn.rates.sent)
                    }
                    VStack {
                        traffic("Downloaded", icon: "arrow.down", bytes: sample.received, rate: vpn.rates.received)
                        traffic("Uploaded", icon: "arrow.up", bytes: sample.sent, rate: vpn.rates.sent)
                    }
                }
                labeledValue("Server", value: profile.server + "\n" + (profile.location.isEmpty ? "Location not provided" : profile.location), icon: "server.rack")
                if !sample.address.isEmpty { labeledValue("Your VPN IP", value: sample.address, icon: "network") }
            } else if let failure {
                Text(failure).font(.subheadline).multilineTextAlignment(.center)
            } else if busy {
                ProgressView()
            }
            if connected || reconnecting {
                action("Disconnect") { Task { await vpn.disconnect() } }
            } else if busy {
                action("Cancel") { Task { await vpn.disconnect() } }.disabled(vpn.status == .disconnecting)
            } else {
                action(failure == nil ? "Connect" : "Retry") { Task { await vpn.connect() } }
                if failure != nil { NavigationLink("View log") { ActivityView() } }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .background(color.opacity(0.19), in: RoundedRectangle(cornerRadius: 30))
    }

    private func profileRow(_ profile: VPNProfile) -> some View {
        HStack(spacing: 4) {
            Button {
                if vpn.selectedID == profile.id, vpn.isConnected || vpn.isBusy { return }
                if vpn.isConnected || vpn.isBusy { confirmation = .switchTo(profile) }
                else { Task { await vpn.connect(to: profile) } }
            } label: {
                row(profile.name, detail: [profile.server, profile.location.isEmpty ? "Location not provided" : profile.location]
                    .joined(separator: " · "), icon: vpn.selectedID == profile.id ? "shield.fill" : "shield")
            }
            .buttonStyle(.plain)
            Menu {
                Button("Edit", systemImage: "pencil") { sheet = .profile(profile) }
                Button("Delete", systemImage: "trash", role: .destructive) { confirmation = .delete(profile) }
                    .disabled(vpn.selectedID == profile.id && (vpn.isBusy || vpn.isConnected))
            } label: {
                Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Options for \(profile.name)")
            .padding(.trailing, 4)
        }
    }

    private func row(_ title: String, detail: String, icon: String, trailing: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(Color.vpnTint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let trailing { Image(systemName: trailing).foregroundStyle(.secondary).accessibilityHidden(true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .contentShape(Rectangle())
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.vpnTint)
                .accessibilityAddTraits(.isHeader).padding(.leading, 8)
            VStack(alignment: .leading, spacing: 10, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private func networkCheckLabel(_ title: String) -> some View {
        Text(title)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
    }

    private func labeledValue(_ title: String, value: String, icon: String) -> some View {
        HStack(alignment: .top) {
            Label(title, systemImage: icon)
            Spacer()
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    private func traffic(_ title: String, icon: String, bytes: UInt64, rate: Double) -> some View {
        VStack(spacing: 4) {
            Label(title, systemImage: icon).font(.subheadline)
            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .decimal))
                .font(.headline.monospacedDigit())
            Text("\(rate.formatted(.number.precision(.fractionLength(0)))) bit/s")
                .font(.caption.monospacedDigit())
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private func action(_ title: String, perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
        Text(title).frame(maxWidth: .infinity).padding(.vertical, 4)
    }
    .buttonStyle(.borderedProminent)
    .buttonBorderShape(.capsule)
    .controlSize(.large)
}

struct VPNAuthenticationCard: View {
    @EnvironmentObject private var vpn: VPNController
    let prompt: TunnelPrompt

    var body: some View {
        if let fingerprint = prompt.fingerprint {
            certificateCard(prompt, fingerprint: fingerprint)
        } else {
            LoginCard(prompt: prompt, canSave: vpn.selected?.rememberCredentials == true,
                      submit: vpn.answer, cancel: vpn.disconnect)
                .id(prompt.id)
        }
    }

    private func certificateCard(_ prompt: TunnelPrompt, fingerprint: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Certificate warning", systemImage: "exclamationmark.shield").font(.title2.bold())
            Text(prompt.message ?? "")
            Text("Continue only if you know this fingerprint.")
            Text(fingerprint).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            Button("Copy fingerprint") { UIPasteboard.general.string = fingerprint }
            Button("Just once") { Task { _ = await vpn.answer(.init(id: prompt.id, trust: "once")) } }
            Button("Always connect") { Task { _ = await vpn.answer(.init(id: prompt.id, trust: "always")) } }
            Button("Don’t connect", role: .destructive) { Task { _ = await vpn.answer(.init(id: prompt.id, trust: "reject")) } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 26))
    }
}

private struct LoginCard: View {
    let prompt: TunnelPrompt
    let canSave: Bool
    let submit: (TunnelReply) async -> Bool
    let cancel: () async -> Void

    @State private var values: [String: String]
    @State private var revealed: Set<String> = []
    @State private var savePassword: Bool
    @State private var pending = false
    @State private var deliveryError = false
    @FocusState private var focus: String?

    init(prompt: TunnelPrompt, canSave: Bool, submit: @escaping (TunnelReply) async -> Bool, cancel: @escaping () async -> Void) {
        self.prompt = prompt
        self.canSave = canSave
        self.submit = submit
        self.cancel = cancel
        _values = State(initialValue: Dictionary(prompt.fields.map { ($0.id, $0.value) }, uniquingKeysWith: { first, _ in first }))
        _savePassword = State(initialValue: prompt.fields.contains { $0.kind == .password && ["password", "held-password"].contains($0.id) && !$0.value.isEmpty })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(prompt.title, systemImage: "lock.shield").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if let banner = prompt.banner { Text(banner).font(.subheadline) }
            if let message = prompt.message { Text(message) }
            if let error = prompt.error { Text(error).foregroundStyle(.red) }
            ForEach(prompt.fields) { field in
                let value = Binding(get: { values[field.id] ?? "" }, set: { values[field.id] = $0 })
                if field.kind == .choice {
                    Picker(field.label, selection: value) {
                        ForEach(field.choices) { Text($0.label).tag($0.id) }
                    }
                } else {
                    HStack {
                        input(field, value: value)
                        if field.kind == .password {
                            Button(revealed.contains(field.id) ? "Hide password" : "Show password",
                                   systemImage: revealed.contains(field.id) ? "eye.slash" : "eye") {
                                if revealed.contains(field.id) { revealed.remove(field.id) } else { revealed.insert(field.id) }
                                focus = field.id
                            }
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }
            }
            if canSave && prompt.fields.contains(where: { ["password", "held-password"].contains($0.id) }) {
                Toggle("Save password", isOn: $savePassword)
            }
            if deliveryError { Text("Couldn’t send the answer. Try again or cancel.").foregroundStyle(.red) }
            action("Connect", perform: send).disabled(pending)
            Button("Cancel") { Task { await cancel() } }
                .frame(maxWidth: .infinity)
        }
        .padding(20)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26))
    }

    private func input(_ field: TunnelPrompt.Field, value: Binding<String>) -> some View {
        let typed = prompt.fields.filter { $0.kind != .choice }.map(\.id)
        let next = typed.firstIndex(of: field.id).flatMap { $0 + 1 < typed.count ? typed[$0 + 1] : nil }
        let contentType: UITextContentType? = switch field.id {
        case "username": .username
        case "password", "held-password": .password
        default: field.kind == .password ? .oneTimeCode : nil
        }
        return Group {
            if field.kind == .password && !revealed.contains(field.id) { SecureField(field.label, text: value) }
            else { TextField(field.label, text: value) }
        }
        .textContentType(contentType)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .textFieldStyle(.roundedBorder)
        .focused($focus, equals: field.id)
        .submitLabel(next == nil ? .done : .next)
        .onSubmit { if let next { focus = next } else { send() } }
    }

    private func send() {
        guard !pending else { return }
        pending = true
        focus = nil
        Task {
            let accepted = await submit(.init(id: prompt.id, fields: values, savePassword: savePassword))
            deliveryError = !accepted
            pending = false
        }
    }
}
