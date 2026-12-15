import SwiftUI

struct RouteTestView: View {
    @EnvironmentObject private var vpn: VPNController
    @State private var destination = ""
    @State private var results: [RouteProbe.Result] = []
    @State private var pending: Task<Void, Never>?
    @State private var progress = ""
    @State private var resultsSession: VPNController.RouteTestSession?
    @State private var reconnectCheck: ReconnectCheck?
    @State private var saving = false
    @State private var reconnecting = false
    @State private var showsReconnectConfirmation = false
    @State private var testedAt: Date?
    @State private var error: String?
    @FocusState private var editing: Bool

    private struct ReconnectCheck {
        let profileID: UUID
        let destinations: [String]
    }

    private let presets = MainlandChinaRoutes.presets

    private var eligibleResults: [RouteProbe.Result] {
        guard let resultsSession else { return [] }
        let routes = Set(vpn.eligibleDirectRoutes(results, session: resultsSession))
        return results.filter { $0.directRoute.map(routes.contains) == true }
    }

    private var isReady: Bool {
        vpn.isConnected && !(vpn.snapshot.map { RouteProbe.vpnAddresses($0.address) } ?? []).isEmpty
    }

    var body: some View {
        List {
            if reconnecting, let prompt = vpn.prompt {
                Section { VPNAuthenticationCard(prompt: prompt) }
            }
            Section {
                if !isReady {
                    Label("Connect the VPN before testing a route.", systemImage: "network.slash")
                        .foregroundStyle(.secondary)
                }
                Button("Test all \(presets.count)") { run(presets.map(\.1)) }
                    .disabled(!isReady || pending != nil)
                if vpn.activeProfile?.routing.mode == .mainlandChinaDirect {
                    Button("Refresh service routes and test") { run(presets.map(\.1), refreshing: true) }
                        .disabled(!isReady || pending != nil)
                }
                ForEach(presets, id: \.1) { name, host in
                    Button {
                        run([host])
                    } label: {
                        LabeledContent(name, value: host)
                    }
                    .disabled(!isReady || pending != nil)
                }
            } header: {
                Text("Sample endpoints")
            } footer: {
                Text("These results apply to the test connections. Each app can use other servers and protocols.")
            }

            Section("Custom destination") {
                TextField("Hostname or IP address", text: $destination)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($editing)
                    .onSubmit { run([destination]) }
                Button("Test destination") { run([destination]) }
                    .disabled(!isReady || pending != nil || destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if pending != nil {
                Section {
                    ProgressView(progress)
                    if !reconnecting && !saving {
                        Button("Cancel") { reset() }
                    }
                }
            }
            if let error {
                Section { Text(error).foregroundStyle(.secondary) }
            }
            if let reconnectCheck, pending == nil {
                Section {
                    Button("Reconnect and retest") { showsReconnectConfirmation = true }
                        .disabled(vpn.selectedID != reconnectCheck.profileID || vpn.isBusy)
                }
            }
            if !results.isEmpty {
                Section {
                    if !eligibleResults.isEmpty {
                        Button("Add all to direct routes") { add(eligibleResults) }
                            .disabled(pending != nil)
                    }
                    ForEach(results) { result in
                        resultRow(result)
                    }
                } header: {
                    Text("Results")
                } footer: {
                    if let testedAt { Text("Tested at \(testedAt.formatted(date: .omitted, time: .standard))") }
                }
            }
        }
        .navigationTitle("Test routes")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: vpn.isConnected) { _, connected in
            if !connected && !reconnecting && !saving && reconnectCheck == nil { reset() }
        }
        .onChange(of: vpn.snapshot?.address) { _, _ in
            if !reconnecting && !saving && reconnectCheck == nil { reset() }
        }
        .alert("Reconnect the VPN?", isPresented: $showsReconnectConfirmation) {
            Button("Reconnect") { reconnectAndRetest() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The VPN will disconnect briefly. You may need to sign in again.")
        }
        .onDisappear { reset() }
    }

    private func resultRow(_ result: RouteProbe.Result) -> some View {
        let (label, icon, color): (String, String, Color) = switch result.outcome {
        case .direct: ("Direct", "arrow.up.right", .green)
        case .vpn: ("Through VPN", "shield.fill", .vpnTint)
        case .unknown: ("Route unconfirmed", "questionmark.circle", .secondary)
        case .unreachable: ("Couldn’t connect on port 443", "exclamationmark.circle", .secondary)
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(result.destination).font(.headline).textSelection(.enabled)
            Label(label, systemImage: icon).foregroundStyle(color)
            if let remoteIP = result.remoteIP { LabeledContent("Destination IP", value: remoteIP) }
            if let localIP = result.localIP { LabeledContent("Source IP", value: localIP) }
            if eligibleResults.contains(where: { $0.id == result.id }) {
                Button("Add direct route") { add([result]) }
                    .buttonStyle(.borderless)
                    .disabled(pending != nil)
            }
        }
        .font(.subheadline)
    }

    private func reset() {
        pending?.cancel()
        pending = nil
        reconnectCheck = nil
        saving = false
        reconnecting = false
        resultsSession = nil
        results = []
        testedAt = nil
        error = nil
    }

    private func run(_ hosts: [String], refreshing: Bool = false) {
        guard isReady, pending == nil, let snapshot = vpn.snapshot else { return }
        let destinations = hosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard destinations.allSatisfy({ RouteProbe.host($0) != nil }) else {
            reset()
            error = "Enter a hostname or an IP address."
            return
        }
        let addresses = RouteProbe.vpnAddresses(snapshot.address)
        editing = false
        reset()
        let session = vpn.directRouteSession
        progress = refreshing ? "Refreshing and testing routes…" : "Testing on TCP port 443…"
        pending = Task {
            let observations: [RouteProbe.Result]
            if refreshing {
                let check = await vpn.refreshAndTestMainlandRoutes(snapshot: snapshot)
                observations = check.results
                if !Task.isCancelled, !check.updated {
                    error = "Couldn’t update the service routes on this connection."
                }
            } else {
                observations = await RouteProbe.run(destinations, vpnAddresses: addresses)
            }
            guard !Task.isCancelled else { return }
            pending = nil
            guard vpn.isConnected, vpn.snapshot?.connectedAt == snapshot.connectedAt,
                  vpn.snapshot?.address == snapshot.address else {
                error = "The VPN changed during the test. Try again after reconnecting."
                return
            }
            results = observations
            resultsSession = session == vpn.directRouteSession ? session : nil
            testedAt = Date()
        }
    }

    private func add(_ selection: [RouteProbe.Result]) {
        guard pending == nil, let resultsSession else { return }
        let routes = vpn.eligibleDirectRoutes(selection, session: resultsSession)
        guard !routes.isEmpty else { return }
        var seen = Set<String>()
        let destinations = (routes.map(\.address) + selection.map(\.destination)).filter { seen.insert($0).inserted }
        error = nil
        reconnectCheck = nil
        progress = "Saving direct routes…"
        saving = true
        pending = Task {
            defer {
                if !Task.isCancelled {
                    saving = false
                    pending = nil
                }
            }
            do {
                let applied = try await vpn.addDirectRoutes(selection, session: resultsSession)
                guard !Task.isCancelled else { return }
                let check = ReconnectCheck(profileID: resultsSession.profileID, destinations: destinations)
                if applied, resultsSession == vpn.directRouteSession {
                    progress = "Retesting saved routes…"
                    await retest(check, session: resultsSession)
                } else {
                    reconnectCheck = check
                    error = "Routes saved. Reconnect to apply them and retest."
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func reconnectAndRetest() {
        guard pending == nil, let check = reconnectCheck else { return }
        error = nil
        reconnecting = true
        progress = "Reconnecting…"
        pending = Task {
            defer {
                if !Task.isCancelled {
                    reconnecting = false
                    pending = nil
                }
            }
            guard await vpn.reconnectForDirectRoutes(profileID: check.profileID),
                  let session = vpn.directRouteSession else {
                if !Task.isCancelled { error = vpn.lastError ?? "Routes saved. The VPN couldn’t reconnect." }
                return
            }
            progress = "Retesting saved routes…"
            await retest(check, session: session)
        }
    }

    private func retest(_ check: ReconnectCheck, session: VPNController.RouteTestSession) async {
        let observations = await RouteProbe.run(check.destinations, vpnAddresses: RouteProbe.vpnAddresses(session.address))
        guard !Task.isCancelled else { return }
        guard vpn.directRouteSession == session else {
            error = "The VPN changed during the retest. Run Test Routes again."
            return
        }
        if resultsSession == session {
            let updated = Set(observations.map(\.destination))
            results.removeAll { updated.contains($0.destination) }
            results.append(contentsOf: observations)
        } else {
            results = observations
        }
        resultsSession = session
        reconnectCheck = nil
        testedAt = Date()
    }
}
