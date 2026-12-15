import Foundation
import NetworkExtension
import SwiftUI
import UIKit

/// Owns the single VPN configuration and drives connect/disconnect.
@MainActor
final class VPNController: ObservableObject {
    static let shared = VPNController()

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var lastError: String?
    @Published private(set) var profiles: [VPNProfile] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var prompt: TunnelPrompt?
    @Published private(set) var snapshot: TunnelSnapshot?
    @Published private(set) var rates = (received: 0.0, sent: 0.0)
    @Published private(set) var starting = false
    @Published var showsPrivacyDisclosure = false
    @Published private(set) var activeProfile: VPNProfile?

    var selected: VPNProfile? { profiles.first { $0.id == selectedID } }
    struct RouteTestSession: Equatable {
        let profileID: UUID
        let connectedAt: Date
        let address: String
    }

    var directRouteSession: RouteTestSession? {
        guard isConnected, let profile = activeProfile, profile.routing.mode == .mainlandChinaDirect,
              let snapshot else { return nil }
        return RouteTestSession(profileID: profile.id, connectedAt: snapshot.connectedAt, address: snapshot.address)
    }

    private var polling: Task<Void, Never>?
    private var initialServiceRefresh: Task<Void, Never>?
    private var serviceRefreshSession: Date?
    private var previousSample: (TunnelSnapshot, Date)?
    private var submittedPromptID: UUID?
    private static let privacyDisclosureKey = "acceptedVPNPrivacyDisclosureV1"

    func save(_ profile: VPNProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) { profiles[index] = profile }
        else {
            profiles.append(profile)
            if selectedID == nil { selectedID = profile.id }
        }
        persistProfiles()
    }

    func delete(_ profile: VPNProfile) {
        guard selectedID != profile.id || (!isConnected && !isBusy) else { return }
        profiles.removeAll { $0.id == profile.id }
        profile.forget()
        for suffix in [".ca", ".certificate", ".key"] { KeychainItem.delete(profile.id.uuidString + suffix) }
        if selectedID == profile.id { selectedID = profiles.first?.id }
        inOrder {
            if let manager = self.manager,
               let configuration = manager.protocolConfiguration as? NETunnelProviderProtocol,
               let data = configuration.providerConfiguration?[AppConfig.profileKey] as? Data,
               (try? JSONDecoder().decode(VPNProfile.self, from: data).id) == profile.id {
                KeychainItem.delete(SavedSessionItem.account)
                try? await manager.removeFromPreferences()
                if let observer = self.observer { NotificationCenter.default.removeObserver(observer) }
                self.manager = nil
                await self.load()
            }
        }
        persistProfiles()
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: "profiles") }
        UserDefaults.standard.set(selectedID?.uuidString, forKey: "selectedProfile")
    }

    func connect(to profile: VPNProfile) async {
        guard profiles.contains(where: { $0.id == profile.id }) else { return }
        if (isConnected || isBusy), selectedID != profile.id {
            await disconnect()
            if let manager {
                await VPNQuickControl.wait(manager.connection, whileIn: [.connected, .reasserting, .connecting, .disconnecting], upTo: 8)
                guard [.invalid, .disconnected].contains(manager.connection.status) else {
                    lastError = "The current VPN is still stopping. Try switching again in a moment."
                    return
                }
            }
        }
        if selectedID != profile.id { KeychainItem.delete(SavedSessionItem.account) }
        selectedID = profile.id
        persistProfiles()
        await connect()
    }

    func answer(_ reply: TunnelReply) async -> Bool {
        guard prompt?.id == reply.id else { return false }
        if await message(.answer(reply)) == Data([1]) {
            submittedPromptID = reply.id
            if prompt?.id == reply.id { prompt = nil }
            return true
        }
        return false
    }

    func eligibleDirectRoutes(_ results: [RouteProbe.Result], session: RouteTestSession) -> [SavedDirectRoute] {
        guard session == directRouteSession, let protected = snapshot?.protectedRouteAddresses else { return [] }
        let protectedAddresses = Set(protected)
        var seen = Set<SavedDirectRoute>()
        return results.compactMap(\.directRoute).filter {
            !protectedAddresses.contains($0.address) && seen.insert($0).inserted
        }
    }

    /// Save in one Keychain write, then ask the extension to reload the saved list.
    func addDirectRoutes(_ results: [RouteProbe.Result], session: RouteTestSession) async throws -> Bool {
        let incoming = eligibleDirectRoutes(results, session: session)
        guard !incoming.isEmpty else { throw DirectRouteError.stale }
        let saved = try SavedDirectRoute.load(profileID: session.profileID)
        var known = Set(saved)
        let additions = incoming.filter { known.insert($0).inserted }
        guard known.count <= 128 else { throw DirectRouteError.limit }
        if !additions.isEmpty {
            try SavedDirectRoute.save(saved + additions, profileID: session.profileID)
        }
        await initialServiceRefresh?.value
        return await updateMainlandServiceRoutes(nil, session: session)
    }

    /// The caller saves the removal first so both an on-demand start and this
    /// live refresh see the same list.
    func applyDirectRouteRemoval(profileID: UUID) async -> Bool {
        guard let session = directRouteSession, session.profileID == profileID else { return true }
        await initialServiceRefresh?.value
        let addresses = await resolvedServiceAddresses(profileID: profileID)
        return await updateMainlandServiceRoutes(addresses.sorted(), session: session)
    }

    func reconnectForDirectRoutes(profileID: UUID) async -> Bool {
        guard let profile = profiles.first(where: { $0.id == profileID }),
              profile.routing.mode == .mainlandChinaDirect, selectedID == profileID,
              !isBusy, let connection = manager?.connection else { return false }
        if isConnected {
            guard activeProfile?.id == profileID else { return false }
            await disconnect()
            await VPNQuickControl.wait(connection, whileIn: [.connected, .disconnecting, .reasserting], upTo: 8)
        }
        guard !Task.isCancelled, selectedID == profileID,
              [.disconnected, .invalid].contains(connection.status) else { return false }
        await connect()
        let deadline = Date().addingTimeInterval(160)
        while !Task.isCancelled, selectedID == profileID, Date() < deadline {
            if directRouteSession?.profileID == profileID { return true }
            if !isBusy && !isConnected { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    enum DirectRouteError: LocalizedError {
        case stale, limit

        var errorDescription: String? {
            switch self {
            case .stale: "These results no longer match the active VPN. Run the test again."
            case .limit: "This profile already has the maximum number of saved routes. Remove a saved route and try again."
            }
        }
    }

    private func resolvedServiceAddresses(profileID: UUID) async -> Set<String> {
        let saved = (try? SavedDirectRoute.load(profileID: profileID)) ?? []
        return await RouteProbe.resolveMainlandServices(saved: saved)
    }

    /// Refresh from the phone's resolver, then check new connections. A CDN
    /// can return another address on the next lookup, so retry with exact
    /// destinations observed through the VPN as well as the DNS answers.
    func refreshAndTestMainlandRoutes(snapshot: TunnelSnapshot) async -> (results: [RouteProbe.Result], updated: Bool) {
        await initialServiceRefresh?.value
        guard let session = directRouteSession, session.connectedAt == snapshot.connectedAt,
              session.address == snapshot.address else { return ([], false) }
        let hosts = MainlandChinaRoutes.presets.map(\.1)
        let vpnAddresses = RouteProbe.vpnAddresses(snapshot.address)
        var routes = await resolvedServiceAddresses(profileID: session.profileID)
        var observations: [RouteProbe.Result] = []
        var updated = false

        for attempt in 1...4 {
            guard !Task.isCancelled, session == directRouteSession else { break }
            if !routes.isEmpty {
                guard await updateMainlandServiceRoutes(routes.sorted(), session: session) else { break }
                updated = true
            }
            observations = await RouteProbe.run(hosts, vpnAddresses: vpnAddresses)
            if observations.allSatisfy({ $0.outcome == .direct }) || attempt == 4 { break }

            var next = routes
            for result in observations where result.outcome == .vpn {
                if let ip = result.remoteIP, let route = MainlandChinaRoutes.serviceHostRoute(ip),
                   next.count < MainlandChinaRoutes.maximumServiceAddresses {
                    next.insert(route.address)
                }
            }
            guard next != routes else { break }
            routes = next
        }
        if observations.isEmpty, !Task.isCancelled, session == directRouteSession {
            observations = await RouteProbe.run(hosts, vpnAddresses: vpnAddresses)
        }
        return (observations, updated)
    }

    private func refreshServicesOnConnection(_ sample: TunnelSnapshot) {
        guard let session = directRouteSession, serviceRefreshSession != sample.connectedAt else { return }
        serviceRefreshSession = sample.connectedAt
        initialServiceRefresh?.cancel()
        initialServiceRefresh = Task {
            let addresses = await resolvedServiceAddresses(profileID: session.profileID)
            guard !Task.isCancelled, !addresses.isEmpty else { return }
            _ = await updateMainlandServiceRoutes(addresses.sorted(), session: session)
        }
    }

    private func updateMainlandServiceRoutes(_ addresses: [String]?, session: RouteTestSession) async -> Bool {
        guard !Task.isCancelled, session == directRouteSession else { return false }
        return await message(.updateMainlandServiceRoutes(
            profileID: session.profileID, connectedAt: session.connectedAt, addresses: addresses
        )) == Data([1])
    }

    private func message(_ message: TunnelMessage) async -> Data? {
        guard let session = manager?.connection as? NETunnelProviderSession,
              let data = try? JSONEncoder().encode(message) else { return nil }
        return await withCheckedContinuation { continuation in
            do { try session.sendProviderMessage(data) { continuation.resume(returning: $0) } }
            catch { continuation.resume(returning: nil) }
        }
    }

    private func pollTunnel() {
        guard polling == nil, isConnected || isBusy else { return }
        polling = Task { @MainActor in
            defer { polling = nil }
            while !Task.isCancelled, isConnected || isBusy {
                if let data = await message(.status),
                   let state = try? JSONDecoder().decode(TunnelState.self, from: data),
                   isConnected || isBusy {
                    if state.prompt?.id != submittedPromptID, prompt?.id != state.prompt?.id {
                        prompt = state.prompt
                    }
                    if let sample = state.snapshot {
                        snapshot = sample
                        refreshServicesOnConnection(sample)
                        let now = Date()
                        if let (previous, date) = previousSample,
                           previous.connectedAt == sample.connectedAt,
                           sample.received >= previous.received, sample.sent >= previous.sent {
                            let seconds = max(0.1, now.timeIntervalSince(date))
                            rates = (Double(sample.received - previous.received) * 8 / seconds,
                                     Double(sample.sent - previous.sent) * 8 / seconds)
                        }
                        previousSample = (sample, now)
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    @Published private(set) var autoNetworks: [String] {
        didSet {
            UserDefaults.standard.set(autoNetworks, forKey: "autoNetworks")
        }
    }
    /// Like Cisco's Connect On Demand: after you connect, iOS keeps the VPN up on any
    /// network and starts it again if it drops.
    @Published var stayConnected: Bool {
        didSet {
            UserDefaults.standard.set(stayConnected, forKey: "stayConnected")
            inOrder { await self.applyOnDemand() }
            if stayConnected { armOnDemandIfConnected() } // already connected: keep it up from now
        }
    }

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    /// The last configuration change queued by inOrder.
    private var lastQueued: Task<Void, Never>?
    /// New on-demand rules wait while the VPN is connecting: saving the configuration
    /// then can restart the attempt, which means another Duo push.
    private var rulesSavePending = false
    /// Bump when onDemandRules() changes, so existing installs pick up the new rules.
    private static let onDemandRulesVersion = 2

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "profiles") {
            profiles = (try? JSONDecoder().decode([VPNProfile].self, from: data)) ?? []
        }
        selectedID = defaults.string(forKey: "selectedProfile").flatMap(UUID.init(uuidString:))
        autoNetworks = defaults.stringArray(forKey: "autoNetworks") ?? []
        stayConnected = defaults.object(forKey: "stayConnected") as? Bool ?? true
        if selected == nil { selectedID = profiles.first?.id }
    }

    var isConnected: Bool { status == .connected }
    var isBusy: Bool { starting || [.connecting, .disconnecting, .reasserting].contains(status) }

    func load() async {
        guard manager == nil else { return }
        let existing = (try? await NETunnelProviderManager.loadAllFromPreferences())?.first
        manager = existing ?? NETunnelProviderManager()
        observeStatus()
        pollTunnel()
        if existing != nil, UserDefaults.standard.integer(forKey: "onDemandRulesVersion") < Self.onDemandRulesVersion {
            inOrder { await self.applyOnDemand() } // records the version once saved
        }
        armOnDemandIfConnected() // e.g. connected from Control Center while the app wasn't running
        disarmIfNothingToRejoin()
    }

    /// Re-reads the VPN status, e.g. on returning from the Duo app.
    func refresh() {
        guard manager != nil else { return }
        statusChanged()
    }

    // MARK: Actions

    func acceptPrivacyDisclosure() async {
        guard showsPrivacyDisclosure else { return }
        UserDefaults.standard.set(true, forKey: Self.privacyDisclosureKey)
        showsPrivacyDisclosure = false
        await connect()
    }

    func connect() async {
        lastError = nil
        await load()
        guard let profile = selected else { return lastError = "Add a VPN profile first." }
        guard !starting, ![.connected, .reasserting].contains(status) else { return }
        guard UserDefaults.standard.bool(forKey: Self.privacyDisclosureKey) else {
            showsPrivacyDisclosure = true
            return
        }
        starting = true
        defer {
            starting = false
            refresh()
        }
        ConnectIntent.set(disconnected: false)
        var started: NEVPNConnection?
        await inOrder {
            guard let m = self.manager else { return }
            guard await self.mayStartLogin(m) else { return }
            do {
                let m = try await self.savedManager(profile) // saves on-demand off
                // iOS may have an automatic attempt under way (it can only rejoin); a start
                // sent while one is running or stopping is ignored.
                let settled = await VPNQuickControl.settle(m.connection)
                guard !ConnectIntent.disconnected else { return } // Disconnect tapped meanwhile
                switch settled {
                case .connected, .reasserting: return
                case .disconnected, .invalid: break
                default: return self.lastError = "The last attempt is still stopping. Tap Connect again in a moment."
                }
                // Auto-connect stays off until the VPN is up (see armOnDemandIfConnected).
                try (m.connection as? NETunnelProviderSession)?
                    .startTunnel(options: [AppConfig.manualStartKey: true as NSNumber, AppConfig.interactiveStartKey: true as NSNumber])
                self.pollTunnel()
                // Until iOS reports the start, so a Connect queued behind this one sees it.
                await VPNQuickControl.wait(m.connection, whileIn: [.disconnected, .invalid])
                started = m.connection
            } catch {
                self.lastError = error.localizedDescription
            }
        }.value
        if let started { armWhenConnected(started) }
    }

    /// Turns Stay Connected on once this login is through. Approving Duo usually means
    /// leaving the app, for the Duo app or its notification, and iOS suspends the app
    /// soon after; it would then miss the VPN coming up, and Stay Connected would stay
    /// off until you next opened the app, so a drop meanwhile would leave the VPN off.
    /// Background time lets it see the login through. iOS allows about 30 s; after a
    /// slower approval it's armed the next time the app opens, as before.
    private func armWhenConnected(_ c: NEVPNConnection) {
        let app = UIApplication.shared
        let task = BackgroundTask()
        task.id = app.beginBackgroundTask(withName: "Turn on Stay Connected") { task.end() }
        Task { @MainActor in
            await VPNQuickControl.wait(c, whileIn: [.disconnected, .invalid], upTo: 5) // iOS can be slow to report it
            await VPNQuickControl.wait(c, whileIn: [.connecting], upTo: 120)
            self.refresh() // arms if it's up (statusChanged)
            await self.lastQueued?.value
            task.end()
        }
    }

    /// A background task that ends once, whichever ends it first: the work or iOS.
    @MainActor
    private final class BackgroundTask {
        var id = UIBackgroundTaskIdentifier.invalid
        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    /// Whether Connect should go ahead. Not if the VPN is up, or our own login is
    /// waiting for Duo (say a Shortcut run twice): saving the configuration then could
    /// restart it. A manual login always saves on-demand off first, so connecting with
    /// it on is iOS's automatic attempt, which Connect takes over from.
    private func mayStartLogin(_ m: NETunnelProviderManager) async -> Bool {
        try? await m.loadFromPreferences()
        switch m.connection.status {
        case .connected, .reasserting: return false
        case .connecting:
            guard m.isOnDemandEnabled else { return false } // our own login, waiting for Duo
            guard SavedSessionItem.exists else { return true } // can only fail: take over
            // iOS's automatic attempt rejoining a session: let it finish. Stopping it counts
            // as you turning the VPN off, which logs out, so you'd need Duo again. If it
            // finds the session over, log in, as you asked.
            await VPNQuickControl.wait(m.connection, whileIn: [.connecting], upTo: 45, untilDisconnected: true)
            return [.disconnected, .invalid].contains(m.connection.status)
                && !SavedSessionItem.exists && !ConnectIntent.disconnected
        default: return true
        }
    }

    /// With no session to rejoin, iOS's automatic attempts can only fail ("tap Connect
    /// to log in"), so turn them off, as Cisco's client stops once the session ends.
    /// Mostly for a phone updated from a build that left on-demand on: otherwise the
    /// button keeps flipping to Disconnect while iOS retries. Safe because on-demand is
    /// only turned on once connected, the session is saved before that, and our own
    /// logins run with on-demand off.
    private func disarmIfNothingToRejoin() {
        guard ![.connected, .reasserting].contains(status), let m = manager, !SavedSessionItem.exists else { return }
        inOrder {
            try? await m.loadFromPreferences()
            guard m.isOnDemandEnabled, ![.connected, .reasserting].contains(m.connection.status),
                  !SavedSessionItem.exists else { return }
            m.isOnDemandEnabled = false
            try? await m.saveToPreferences()
        }
    }

    /// Also pauses auto-connect and Stay Connected, otherwise iOS would reconnect
    /// right away. The next Connect turns them back on.
    func disconnect() async {
        lastError = nil
        guard let m = manager else { return }
        ConnectIntent.set(disconnected: true)
        await inOrder {
            try? await m.loadFromPreferences() // the Control Center toggle may have changed it
            m.isOnDemandEnabled = false // saved even if it reads off: another process may be arming it
            try? await m.saveToPreferences()
            m.connection.stopVPNTunnel()
        }.value
    }

    func toggle() async {
        await load()
        if isConnected || isBusy { await disconnect() } else { await connect() }
    }

    func addAutoNetwork(_ ssid: String) {
        let name = ssid.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !autoNetworks.contains(name) else { return }
        autoNetworks.append(name)
        inOrder { await self.applyOnDemand() }
    }

    func removeAutoNetworks(at offsets: IndexSet) {
        autoNetworks.remove(atOffsets: offsets)
        inOrder { await self.applyOnDemand() }
    }

    /// The Wi-Fi network the phone is on now (needs the VPN configuration to exist).
    func currentWiFi() async -> String? {
        await withCheckedContinuation { cont in
            NEHotspotNetwork.fetchCurrent { cont.resume(returning: $0?.ssid) }
        }
    }

    // MARK: Configuration

    /// Saves the configuration with auto-connect off, for a manual start. Connect
    /// turns it back on once the VPN is up.
    private func savedManager(_ profile: VPNProfile) async throws -> NETunnelProviderManager {
        await load()
        let m = manager!
        try? await m.loadFromPreferences() // pick up changes from the toggle; fails if never saved
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppConfig.tunnelBundleID
        proto.serverAddress = profile.server
        proto.username = nil
        var configuration = [AppConfig.profileKey: try JSONEncoder().encode(profile)]
        if profile.routing.mode == .mainlandChinaDirect {
            configuration[MainlandChinaRoutes.configurationKey] = try MainlandChinaRouteStore.tunnelPayload()
        }
        proto.providerConfiguration = configuration
        proto.disconnectOnSleep = false
        m.protocolConfiguration = proto
        m.localizedDescription = profile.name
        m.isEnabled = true
        m.onDemandRules = onDemandRules()
        m.isOnDemandEnabled = false
        try await m.saveToPreferences()
        try await m.loadFromPreferences() // required before starting a freshly saved config
        return m
    }

    /// Runs `work` after every configuration change queued before it. Each one loads,
    /// edits and saves the shared manager, so two at once could undo each other, e.g.
    /// a settings save landing after Disconnect and turning on-demand back on.
    @discardableResult
    private func inOrder(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lastQueued
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        lastQueued = task
        return task
    }

    /// Saves the on-demand rules for the current settings. Returns whether it saved.
    /// Leaves on-demand as it is (off if there are no rules), so a settings change
    /// can't undo a Disconnect, including one from Control Center that's still saving.
    @discardableResult
    private func applyOnDemand() async -> Bool {
        guard let m = manager, m.protocolConfiguration != nil else { return false }
        try? await m.loadFromPreferences()
        if m.connection.status == .connecting {
            rulesSavePending = true // saved once it's done connecting (statusChanged)
            return false
        }
        let rules = onDemandRules()
        m.onDemandRules = rules
        if rules.isEmpty || ConnectIntent.disconnected { m.isOnDemandEnabled = false }
        let savedOn = m.isOnDemandEnabled
        do {
            try await m.saveToPreferences()
            UserDefaults.standard.set(Self.onDemandRulesVersion, forKey: "onDemandRulesVersion")
        } catch {
            return false
        }
        // Control Center may have disconnected since this loaded; don't undo it.
        if savedOn, ConnectIntent.disconnected {
            try? await m.loadFromPreferences()
            m.isOnDemandEnabled = false
            try? await m.saveToPreferences()
        }
        return true
    }

    /// Turns auto-connect (and so Stay Connected) back on once the VPN is up, however
    /// it was connected. Never while it's still connecting: with on-demand on, iOS
    /// can hold other apps' traffic until the VPN is up, Duo's approval included, and
    /// saving the configuration mid-connect can restart the attempt, which sends
    /// another push. Not after a Disconnect (app or Control Center) until the next
    /// connect, even if a late status update still says connected.
    private func armOnDemandIfConnected() {
        guard VPNQuickControl.mayArm(status), !ConnectIntent.disconnected, let m = manager else { return }
        inOrder { await VPNQuickControl.armIfConnected(m) }
    }

    /// Stay connected: keep the VPN up on every network, Wi-Fi or cellular.
    /// Otherwise connect on saved Wi-Fi networks and leave the VPN alone elsewhere.
    private func onDemandRules() -> [NEOnDemandRule] {
        if stayConnected { return [NEOnDemandRuleConnect()] } // matches any interface
        guard !autoNetworks.isEmpty else { return [] }
        let connect = NEOnDemandRuleConnect()
        connect.interfaceTypeMatch = .wiFi
        connect.ssidMatch = autoNetworks
        return [connect, NEOnDemandRuleIgnore()]
    }

    private func observeStatus() {
        guard let m = manager else { return }
        status = m.connection.status
        updateActiveProfile(m)
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: m.connection, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.statusChanged() }
        }
    }

    private func updateActiveProfile(_ manager: NETunnelProviderManager) {
        guard let protocolConfiguration = manager.protocolConfiguration as? NETunnelProviderProtocol,
              let data = protocolConfiguration.providerConfiguration?[AppConfig.profileKey] as? Data else {
            activeProfile = nil
            return
        }
        activeProfile = try? JSONDecoder().decode(VPNProfile.self, from: data)
    }

    private func statusChanged() {
        guard let m = manager else { return }
        let old = status
        status = m.connection.status
        updateActiveProfile(m)
        if isConnected || isBusy {
            pollTunnel()
        } else {
            prompt = nil
            snapshot = nil
            previousSample = nil
            initialServiceRefresh?.cancel()
            initialServiceRefresh = nil
            serviceRefreshSession = nil
            submittedPromptID = nil
            rates = (0, 0)
        }
        if status != .connecting, rulesSavePending {
            rulesSavePending = false
            inOrder { await self.applyOnDemand() }
        }
        if VPNQuickControl.mayArm(status) { armOnDemandIfConnected() }
        if [.disconnected, .connecting].contains(status) { disarmIfNothingToRejoin() }
        VPNQuickControl.reloadControl()
        if status == .disconnected, old != .disconnected, !ConnectIntent.disconnected {
            m.connection.fetchLastDisconnectError { error in
                Task { @MainActor in
                    if !ConnectIntent.disconnected, [.disconnected, .invalid].contains(self.status),
                       let error, (error as NSError).domain != NEVPNConnectionErrorDomain || (error as NSError).code != 0 {
                        self.lastError = error.localizedDescription
                    }
                }
            }
        }
    }
}
