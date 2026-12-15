import Network
import NetworkExtension
import os

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let logger = Logger(subsystem: AppConfig.bundleID, category: "tunnel")
    private let queue = DispatchQueue(label: "\(AppConfig.bundleID).provider")
    private var session: OpaquePointer?
    /// Guards freeing `session` against stopTunnel cancelling it. stopTunnel can't
    /// use `queue`: that's blocked while logging in (waiting for Duo).
    private let sessionLock = NSLock()
    private var _stopping = false
    /// Whether that stop logs out of the server's session (see stopTunnel).
    private var _logOutOnStop = false
    /// The rejoin under way, so a timer can abort it if it hangs (under sessionLock).
    private var _resumeToken: UUID?
    /// Likewise the login under way (see connectWithDeadline), and whether it ran out of time.
    private var _loginToken: UUID?
    private var _loginTimedOut = false
    /// Set by stopTunnel on iOS's thread, read on `queue`.
    private var stopping: Bool { sessionLock.withLock { _stopping } }
    private var pathMonitor: NWPathMonitor?
    private var lastNetwork: String?
    private var watchdog: DispatchSourceTimer?
    /// Set while the connection is down and we're getting it back.
    private var reconnectingSince: Date?
    /// How long it's been down this time while there was a network (see checkReconnect).
    private var downWhileOnline: TimeInterval = 0
    /// When checkReconnect last counted, in time the phone was awake (see awakeNow).
    private var lastDownCheck = PacketTunnelProvider.awakeNow
    /// Set once that's too long, so the connection ending stops the VPN.
    private var givingUp = false
    private var lastReconnectKick = Date.distantPast
    /// Bumped whenever a reconnect starts, so the result of an earlier one (such as a
    /// slow settings update) can't mark a newer one as done or end it.
    private var reconnectEpoch = 0
    /// Tunnel settings: the last ones iOS confirmed, and the newest the server sent.
    private var installedKey: String?
    private var wanted: WantedSettings?
    private var applyingSettings = false
    // Keep the gateway settings separate from the short-lived service IPs so
    // replacing DNS answers also removes exclusions that are no longer needed.
    private var gatewaySettings: NEPacketTunnelNetworkSettings?
    private var serviceRoutes: Set<VPNSubnet> = []
    private var savedDirectRoutes: Set<VPNSubnet> = []

    private struct WantedSettings {
        let key: String
        let settings: NEPacketTunnelNetworkSettings
        let epoch: Int // the reconnect that produced them
    }
    private var pendingReconnect: DispatchWorkItem?
    /// The next try at rejoining the session on a new connection (see rejoin).
    private var pendingRejoin: DispatchWorkItem?
    private var lastRejoin = Date.distantPast
    private var rejoinTries = 0
    private var server = ""
    private var profile = VPNProfile()
    private var chinaRoutes: MainlandChinaRoutes?
    private var interactive = false
    private var credentials = SavedCredentials()
    private var savePassword = false
    private var heldPassword: String?
    private var trustOnce: [String: String] = [:]
    private var prompt: TunnelPrompt?
    private var answer: TunnelReply?
    private var promptSignal: DispatchSemaphore?
    private var snapshot: TunnelSnapshot?
    private var rawReceived: UInt64 = 0
    private var rawSent: UInt64 = 0
    private var networkDeadline = DispatchTime.now()
    private var credentialDirectory: URL?

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let message = try? JSONDecoder().decode(TunnelMessage.self, from: messageData)
        if case .updateMainlandServiceRoutes(let profileID, let connectedAt, let addresses) = message {
            queue.async {
                self.updateServiceRoutes(addresses, profileID: profileID, connectedAt: connectedAt, reply: completionHandler)
            }
            return
        }
        let reply: Data? = sessionLock.withLock {
            switch message {
            case .status:
                if snapshot != nil, let session { ocb_request_stats(session) }
                return try? JSONEncoder().encode(TunnelState(prompt: prompt, snapshot: snapshot))
            case .answer(let response):
                guard response.id == prompt?.id, answer == nil, !_stopping else { return nil }
                answer = response
                promptSignal?.signal()
                return Data([1])
            case .updateMainlandServiceRoutes, nil: return nil
            }
        }
        completionHandler?(reply)
    }

    private func updateServiceRoutes(_ addresses: [String]?, profileID: UUID, connectedAt: Date,
                                     reply: ((Data?) -> Void)?) {
        guard chinaRoutes != nil, profile.id == profileID,
              sessionLock.withLock({ snapshot?.connectedAt == connectedAt }),
              tunFD >= 0, !stopping, !reasserting, !applyingSettings, let gatewaySettings,
              (addresses?.count ?? 0) <= MainlandChinaRoutes.maximumServiceAddresses,
              let saved = try? loadSavedDirectRoutes() else {
            reply?(nil)
            return
        }
        let routes = addresses.map { Set($0.compactMap(MainlandChinaRoutes.serviceHostRoute)) } ?? serviceRoutes
        if routes == serviceRoutes, saved == savedDirectRoutes { reply?(Data([1])); return }

        applyingSettings = true
        setTunnelNetworkSettings(settings(gatewaySettings, adding: routes.union(saved))) { error in
            self.queue.async {
                self.applyingSettings = false
                let applied = error == nil && self.tunFD >= 0 && !self.stopping
                if applied {
                    self.serviceRoutes = routes
                    self.savedDirectRoutes = saved
                    self.log("Refreshed mainland service routes (\(routes.count) DNS or test addresses)")
                }
                reply?(applied ? Data([1]) : nil)
                if self.wanted != nil { self.applyWantedSettings() }
            }
        }
    }

    private func loadSavedDirectRoutes() throws -> Set<VPNSubnet> {
        guard chinaRoutes != nil else { return [] }
        return Set(try SavedDirectRoute.load(profileID: profile.id).compactMap {
            MainlandChinaRoutes.serviceHostRoute($0.address)
        })
    }

    private func protectedRoutes(in settings: NEPacketTunnelNetworkSettings) -> Set<VPNSubnet> {
        let addresses = (settings.dnsSettings?.servers ?? []) + [settings.tunnelRemoteAddress]
            + (settings.ipv4Settings?.addresses ?? []) + (settings.ipv6Settings?.addresses ?? [])
        return Set(addresses.compactMap(VPNSubnet.init))
    }

    private func settings(_ base: NEPacketTunnelNetworkSettings,
                          adding routes: Set<VPNSubnet>) -> NEPacketTunnelNetworkSettings {
        guard !routes.isEmpty else { return base }
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: base.tunnelRemoteAddress)
        settings.mtu = base.mtu
        settings.dnsSettings = base.dnsSettings
        let eligible = routes.subtracting(protectedRoutes(in: base)).sorted { $0.address < $1.address }

        if let ipv4 = base.ipv4Settings {
            let updated = NEIPv4Settings(addresses: ipv4.addresses, subnetMasks: ipv4.subnetMasks)
            let existing = ipv4.excludedRoutes ?? []
            let excludedHosts = Set(existing.filter { $0.destinationSubnetMask == "255.255.255.255" }.map(\.destinationAddress))
            updated.includedRoutes = ipv4.includedRoutes
            updated.excludedRoutes = existing + eligible.filter { !$0.ipv6 && !excludedHosts.contains($0.address) }
                .map { NEIPv4Route(destinationAddress: $0.address, subnetMask: "255.255.255.255") }
            settings.ipv4Settings = updated
        }
        if let ipv6 = base.ipv6Settings {
            let updated = NEIPv6Settings(addresses: ipv6.addresses, networkPrefixLengths: ipv6.networkPrefixLengths)
            let existing = ipv6.excludedRoutes ?? []
            let excludedHosts = Set(existing.filter { $0.destinationNetworkPrefixLength.intValue == 128 }.map(\.destinationAddress))
            updated.includedRoutes = ipv6.includedRoutes
            updated.excludedRoutes = existing + eligible.filter { $0.ipv6 && !excludedHosts.contains($0.address) }
                .map { NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: 128) }
            settings.ipv6Settings = updated
        }
        return settings
    }

    private func ask(_ request: TunnelPrompt) -> TunnelReply? {
        guard interactive, !stopping else { return nil }
        let signal = DispatchSemaphore(value: 0)
        let published = sessionLock.withLock {
            guard !_stopping else { return false }
            prompt = request
            promptSignal = signal
            return true
        }
        guard published else { return nil }
        _ = signal.wait(timeout: .now() + 150)
        return sessionLock.withLock {
            defer {
                answer = nil
                prompt = nil
                promptSignal = nil
                networkDeadline = .now() + 100
            }
            return _stopping ? nil : answer
        }
    }

    private func authenticate(_ form: UnsafeMutablePointer<oc_auth_form>) -> Int32 {
        sessionLock.withLock { networkDeadline = .now() + 100 }
        func string(_ value: UnsafeMutablePointer<CChar>?) -> String? {
            value.map { String(cString: $0) }
        }

        let certificatePrompt = string(form.pointee.auth_id) == "openssl_ui" ||
            string(form.pointee.auth_id)?.contains("passphrase") == true
        var fields: [TunnelPrompt.Field] = []
        var options: [String: UnsafeMutablePointer<oc_form_opt>] = [:]
        var current = form.pointee.opts
        while let option = current {
            let opt = option.pointee
            current = opt.next
            guard opt.flags & UInt32(OC_FORM_OPT_IGNORE) == 0, let name = string(opt.name) else { continue }
            let label = string(opt.label) ?? name
            switch opt.type {
            case OC_FORM_OPT_TEXT, OC_FORM_OPT_PASSWORD:
                let secret = opt.type == OC_FORM_OPT_PASSWORD
                let initial = certificatePrompt ? "" :
                    name == "username" ? credentials.username : name == "password" ? credentials.password : ""
                fields.append(.init(id: name, label: label, kind: secret ? .password : .text, value: initial))
            case OC_FORM_OPT_SELECT:
                let select = UnsafeMutableRawPointer(option).assumingMemoryBound(to: oc_form_opt_select.self).pointee
                guard let choices = select.choices, select.nr_choices > 0 else { continue }
                let items: [TunnelPrompt.Field.Choice] = (0..<Int(select.nr_choices)).compactMap { index in
                    guard let choice = choices[index]?.pointee, let id = string(choice.name) else { return nil }
                    return .init(id: id, label: string(choice.label) ?? id)
                }
                guard let first = items.first else { continue }
                let preferred = credentials.groups[name] ?? string(opt._value)
                let selected = items.first { $0.id == preferred } ?? first
                fields.append(.init(id: name, label: label, kind: .choice, value: selected.id, choices: items))
            default: continue
            }
            options[name] = option
        }

        let error = string(form.pointee.error)
        let inputs = fields.filter { $0.kind != .choice }
        let onlyUsername = !certificatePrompt && inputs.count == 1 && inputs[0].id == "username"
        if onlyUsername, interactive, profile.batch != .silent {
            fields.append(.init(id: "held-password", label: "Password", kind: .password, value: credentials.password))
        }
        if !certificatePrompt, inputs.count == 1, inputs[0].id == "password", error == nil,
           let held = heldPassword, !held.isEmpty {
            heldPassword = nil
            guard let option = options["password"] else { return OC_FORM_RESULT_CANCELLED }
            return openconnect_set_option_value(option, held) == 0 ? OC_FORM_RESULT_OK : OC_FORM_RESULT_CANCELLED
        }
        heldPassword = nil

        if fields.isEmpty, error == nil, form.pointee.message == nil, form.pointee.banner == nil {
            return OC_FORM_RESULT_OK
        }
        let defaults = Dictionary(fields.map { ($0.id, $0.value) }, uniquingKeysWith: { _, last in last })
        let complete = fields.allSatisfy { !$0.value.isEmpty }
        let reply: TunnelReply
        if profile.batch != .interactive, complete, error == nil {
            reply = .init(id: UUID(), fields: defaults, savePassword: savePassword)
        } else {
            let request = TunnelPrompt(title: "\(profile.name) login", banner: string(form.pointee.banner),
                                       message: string(form.pointee.message), error: error, fields: fields)
            guard profile.batch != .silent, let submitted = ask(request) else { return OC_FORM_RESULT_CANCELLED }
            reply = submitted
        }

        if let group = form.pointee.authgroup_opt,
           let name = string(group.pointee.form.name), let value = reply.fields[name],
           let choices = group.pointee.choices,
           let index = (0..<Int(group.pointee.nr_choices)).first(where: { string(choices[$0]?.pointee.name) == value }),
           index != Int(form.pointee.authgroup_selection), let option = options[name] {
            guard openconnect_set_option_value(option, value) == 0 else { return OC_FORM_RESULT_CANCELLED }
            form.pointee.authgroup_selection = Int32(index)
            credentials.groups[name] = value
            return OC_FORM_RESULT_NEWGROUP
        }
        if !certificatePrompt {
            if let username = reply.fields["username"] { credentials.username = username }
            if let password = reply.fields["password"] ?? reply.fields["held-password"] {
                credentials.password = password
                savePassword = reply.savePassword
            }
        }
        if onlyUsername { heldPassword = reply.fields["held-password"] }
        for field in fields {
            guard let option = options[field.id], let value = reply.fields[field.id] else { continue }
            if field.kind == .choice { credentials.groups[field.id] = value }
            guard openconnect_set_option_value(option, value) == 0 else { return OC_FORM_RESULT_CANCELLED }
        }
        return OC_FORM_RESULT_OK
    }

    private func trust(host: String, reason: String?, fingerprint: String) -> Int32 {
        if let accepted = trustOnce[host], accepted == fingerprint { return 0 }
        let key = host.lowercased()
        var pins = KeychainItem.decode([String: String].self, from: profile.pinKey) ?? [:]
        let stored = pins[key]
        if stored == fingerprint || (stored == nil && reason == nil) { return 0 }
        let prompt = TunnelPrompt(title: "Certificate warning", banner: nil,
                                  message: "\(host) · \(reason ?? "The saved certificate has changed.")",
                                  error: nil, fingerprint: fingerprint)
        guard let selection = ask(prompt)?.trust else { return 1 }
        if selection == "always" {
            pins[key] = fingerprint
            return KeychainItem.encode(pins, as: profile.pinKey) ? 0 : 1
        }
        if selection == "once" { trustOnce[host] = fingerprint; return 0 }
        return 1
    }

    private func credentialFile(_ name: String) throws -> String {
        guard let encoded = KeychainItem.read(name),
              let data = Data(base64Encoded: encoded) else { return "" }
        if credentialDirectory == nil {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            credentialDirectory = folder
        }
        guard let directory = credentialDirectory else { throw CocoaError(.fileWriteUnknown) }
        let target = directory.appending(path: name)
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return target.path
    }

    private func configure(_ session: OpaquePointer) -> Bool {
        let advanced = profile.advanced
        let prefix = profile.id.uuidString
        do {
            let cert = try credentialFile(prefix + ".certificate")
            let key = try credentialFile(prefix + ".key")
            let ca = try credentialFile(prefix + ".ca")
            let token = profile.useTOTP ? KeychainItem.read(profile.tokenKey) : nil
            return ocb_configure(session, advanced.dtls, advanced.pfs, !advanced.legacyAuth, Int32(advanced.dpd) ?? 0,
                                 advanced.sni, advanced.reportedOS, advanced.userAgent, cert, key, ca, token ?? "") == 0
        } catch {
            return false
        }
    }
    /// iOS's tunnel interface, kept across rejoins. -1 until the tunnel is up.
    private var tunFD: Int32 = -1
    /// Why we ended the connection, when it's our doing rather than OpenConnect's.
    private var endReason: String?

    /// OpenConnect's own limit on retrying a dropped connection. The watchdog restarts
    /// its attempts every minute, so this isn't reached; and when its connection does
    /// end, we rejoin the session on a new one (see rejoin).
    private static let reconnectTimeout: Int32 = 30 * 60
    /// Stop after this long unable to reach the server with a working network, so a
    /// full tunnel can't block the internet indefinitely, say during an outage. Time
    /// offline doesn't count. The session is kept, so the next start rejoins it.
    private static let giveUpAfter: TimeInterval = 30 * 60

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        log(AppConfig.buildDescription)
        // Refresh the Control Center toggle whichever way this ends; otherwise it can
        // keep showing "Connected" after a failed or dropped connection. Before the
        // completion too: iOS may tear this process down right after a failure.
        let done: (Error?) -> Void = { error in
            VPNQuickControl.reloadControl()
            completionHandler(error)
            VPNQuickControl.reloadControl()
        }
        let manual = options?[AppConfig.manualStartKey] != nil
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol,
              let data = proto.providerConfiguration?[AppConfig.profileKey] as? Data,
              let profile = try? JSONDecoder().decode(VPNProfile.self, from: data),
              let server = VPNProfile.address(profile.server) else {
            return done(failure("Open \(AppConfig.displayName) and choose a VPN profile."))
        }
        if profile.routing.mode == .mainlandChinaDirect {
            guard let payload = proto.providerConfiguration?[MainlandChinaRoutes.configurationKey] as? Data,
                  let data = try? (payload as NSData).decompressed(using: .lzfse),
                  let routes = try? MainlandChinaRoutes(data: data as Data) else {
                return done(failure("Open the app and connect again to load the mainland China route list."))
            }
            chinaRoutes = routes
            log("Mainland China direct routing loaded \(routes.ipv4.count) IPv4 and \(routes.ipv6.count) IPv6 ranges")
        } else {
            chinaRoutes = nil
        }
        self.profile = profile
        self.server = server
        self.interactive = options?[AppConfig.interactiveStartKey] != nil
        if profile.rememberCredentials {
            credentials = KeychainItem.decode(SavedCredentials.self, from: profile.credentialKey) ?? .init()
        }
        savePassword = !credentials.password.isEmpty
        let saved = savedSession()
        // One saved for another NetID or server, before you changed it: no use now.
        if saved == nil, SessionStore.load() != nil { SessionStore.clear() }
        if RunMarker.isSet {
            // Set while the tunnel is up, cleared whenever it stops: so the last run ended
            // without stopping, e.g. iOS ended the extension or it crashed.
            log("The VPN extension quit unexpectedly last time")
            RunMarker.clear()
        }
        log("Connecting to \(server) (\(manual ? "manual" : "auto")\(saved != nil ? ", rejoining session" : ""))")

        queue.async {
            var err = [CChar](repeating: 0, count: 512)
            var session: OpaquePointer?
            var rejoined: SavedSession?

            // Rejoin the session from the last login if the server still has it: no
            // password, no Duo. This is how Stay Connected comes back after iOS stops
            // the tunnel, e.g. with no network. An automatic start tries for a while
            // before failing, since the network may still be coming up.
            if let saved {
                for attempt in 1... {
                    let (s, result) = self.resume(saved, err: &err)
                    if let s {
                        session = s
                        rejoined = saved
                        break
                    }
                    if self.stopping { return done(self.failure("Cancelled.")) }
                    if result == OCB_SESSION_ENDED {
                        self.log("The server has ended the saved session")
                        SessionStore.clear()
                        break
                    }
                    if self.interactive { break } // log in instead
                    // Keep the session: iOS tries again later.
                    guard attempt < 4, self.sleepUnlessStopping(Double(attempt) * 5) else {
                        return done(self.failure(self.stopping ? "Cancelled." : String(cString: err)))
                    }
                }
            }

            if session == nil {
                // Started before the first unlock after a restart: the saved session can't
                // be read yet, which doesn't mean it's gone. iOS starts it again later.
                if saved == nil, KeychainItem.isLocked(SavedSessionItem.account) {
                    return done(self.failure("Unlock your iPhone to reconnect the VPN."))
                }
                guard self.interactive else {
                    return done(self.failure("The VPN session has ended. Open \(AppConfig.displayName) to sign in."))
                }
                for attempt in 1... {
                    guard let s = self.newSession(server: server) else {
                        return done(self.failure(self.stopping ? "Cancelled." : "Couldn't start the VPN client with these settings."))
                    }
                    let (result, timedOut) = self.connectWithDeadline(s, err: &err)
                    if result == 0 {
                        session = s
                        if self.profile.rememberCredentials {
                            if !self.savePassword { self.credentials.password = "" }
                            KeychainItem.encode(self.credentials, as: self.profile.credentialKey)
                        }
                        self.credentials = .init()
                        self.heldPassword = nil
                        break
                    }
                    self.finishSession()
                    if self.stopping { return done(self.failure("Cancelled.")) }
                    if timedOut {
                        return done(self.failure("The VPN server stopped answering during the login. Tap Connect to try again."))
                    }
                    let message = String(cString: err)
                    guard result == OCB_UNREACHABLE, attempt < 3 else { return done(self.failure(message)) }
                    self.log("\(message) Trying again")
                    guard self.sleepUnlessStopping(Double(attempt) * 3) else { return done(self.failure("Cancelled.")) }
                }
            }
            guard let s = session else { return done(self.failure("Couldn't start the VPN client.")) }
            self.saveSession(s, rejoined: rejoined)
            // Stopped just as the login finished: don't bring the tunnel up, and don't keep
            // a session you just disconnected.
            if self.stopping {
                if self.sessionLock.withLock({ self._logOutOnStop }) { SessionStore.clear() }
                self.finishSession()
                return done(self.failure("Cancelled."))
            }

            var cfg = ocb_config()
            guard ocb_get_config(s, &cfg) == 0 else {
                self.finishSession()
                return done(self.failure("The server didn't send tunnel settings."))
            }
            let settings = self.networkSettings(cfg)
            let address = [cfg.addr, cfg.addr6].compactMap { $0.map { String(cString: $0) } }.joined(separator: " · ")
            let key = String(cString: cfg.key)
            ocb_config_free(&cfg)

            do {
                self.savedDirectRoutes = try self.loadSavedDirectRoutes()
            } catch {
                self.log("Couldn’t load saved direct routes", isError: true)
            }
            let protected = self.protectedRoutes(in: settings).map(\.address)
            self.setTunnelNetworkSettings(self.settings(settings, adding: self.savedDirectRoutes)) { error in
                self.queue.async {
                    if error == nil {
                        self.installedKey = key
                        self.gatewaySettings = settings
                    }
                }
                if let error {
                    self.queue.async { self.finishSession() }
                    return done(self.failure("Couldn't apply VPN settings: \(error.localizedDescription)"))
                }
                let fd = ocb_find_utun_fd()
                guard fd >= 0 else {
                    self.queue.async { self.finishSession() }
                    return done(self.failure("Couldn't find the tunnel interface."))
                }
                self.sessionLock.withLock {
                    self.snapshot = TunnelSnapshot(address: address, connectedAt: Date(), protectedRouteAddresses: protected)
                }
                self.log("Connected")
                self.sessionLock.withLock { if !self._stopping { RunMarker.set() } } // see stopTunnel
                done(nil)
                self.queue.async {
                    self.tunFD = fd
                    self.watchNetwork()
                    self.run(s)
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        // Log out when you disconnect. When iOS stops the tunnel on its own (no network,
        // sleep, an update), leave the server's session open, like Cisco's client, so
        // the next start rejoins it without Duo.
        let logOut = Self.endsSession(reason)
        log("Stopping (\(Self.describe(reason))\(logOut ? "" : ", keeping the session"))")
        sessionLock.withLock {
            _stopping = true
            promptSignal?.signal()
            _logOutOnStop = logOut
            if let s = session { logOut ? ocb_cancel(s) : ocb_detach(s) }
            RunMarker.clear() // under the lock, so startTunnel can't set it again after
        }
        if logOut { SessionStore.clear() }
        queue.async {
            if let folder = self.credentialDirectory { try? FileManager.default.removeItem(at: folder) }
            self.credentialDirectory = nil
        }
        ActivityLog.flush()
        completionHandler()
        VPNQuickControl.reloadControl()
    }

    // MARK: Helpers

    /// A new OpenConnect session, set as the current one. Nil if creating it failed
    /// or the tunnel is already stopping.
    private func newSession(server: String) -> OpaquePointer? {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let s = ocb_new(server, { ctx, level, line in
            guard let ctx, let line else { return }
            Unmanaged<PacketTunnelProvider>.fromOpaque(ctx).takeUnretainedValue().log(String(cString: line), isError: level == 0)
        }, { ctx, event, cfg in
            guard let ctx else { return }
            let provider = Unmanaged<PacketTunnelProvider>.fromOpaque(ctx).takeUnretainedValue()
            // cfg is only valid during this call.
            let config = cfg.map { (String(cString: $0.pointee.key),
                                    provider.networkSettings($0.pointee)) }
            provider.queue.async {
                switch Int(event) {
                case Int(OCB_ATTEMPT): provider.reconnecting(attempt: true)
                case Int(OCB_RECONNECTED): provider.reconnected(config)
                default: provider.reconnecting()
                }
            }
        }, { ctx, form in
            guard let ctx, let form else { return OC_FORM_RESULT_CANCELLED }
            return Unmanaged<PacketTunnelProvider>.fromOpaque(ctx).takeUnretainedValue().authenticate(form)
        }, { ctx, host, reason, fingerprint in
            guard let ctx, let host, let fingerprint else { return 1 }
            return Unmanaged<PacketTunnelProvider>.fromOpaque(ctx).takeUnretainedValue().trust(
                host: String(cString: host), reason: reason.map { String(cString: $0) },
                fingerprint: String(cString: fingerprint))
        }, { ctx, stats in
            guard let ctx, let stats else { return }
            let provider = Unmanaged<PacketTunnelProvider>.fromOpaque(ctx).takeUnretainedValue()
            provider.sessionLock.withLock {
                let received = stats.pointee.rx_bytes
                let sent = stats.pointee.tx_bytes
                provider.snapshot?.received += received >= provider.rawReceived ? received - provider.rawReceived : received
                provider.snapshot?.sent += sent >= provider.rawSent ? sent - provider.rawSent : sent
                provider.rawReceived = received
                provider.rawSent = sent
            }
        }, ctx) else { return nil }
        guard configure(s) else { ocb_free(s); return nil }
        sessionLock.withLock { rawReceived = 0; rawSent = 0 }
        // Checked under the lock stopTunnel takes, so a stop can't slip in between and
        // leave this session running, say waiting for Duo.
        let stopped = sessionLock.withLock {
            if !_stopping { session = s }
            return _stopping
        }
        if stopped { ocb_free(s) }
        return stopped ? nil : s
    }

    /// The session from the last login, scoped to the saved profile and endpoint.
    private func savedSession() -> SavedSession? {
        SessionStore.load().flatMap { $0.server == server && $0.profileID == profile.id ? $0 : nil }
    }

    /// Keeps what rejoining `s` takes. A rejoin keeps the login's address: on an
    /// IPv6-only network it would read as a translated one.
    private func saveSession(_ s: OpaquePointer, rejoined: SavedSession?) {
        guard let url = ocb_session_url(s), let cookie = ocb_session_cookie(s) else { return }
        SessionStore.save(.init(server: server, url: String(cString: url), cookie: String(cString: cookie),
                                profileID: profile.id,
                                dnsName: rejoined?.dnsName ?? ocb_session_dnsname(s).map { String(cString: $0) },
                                ip: rejoined?.ip ?? ocb_session_ip(s).map { String(cString: $0) }))
    }

    /// Rejoins `saved` on a new OpenConnect session, which becomes the current one.
    /// Returns it, or nil with ocb_resume's result (OCB_SESSION_ENDED if the server no
    /// longer has the session). A connect or TLS handshake has no timeout of its own,
    /// so an attempt that hangs is aborted after 30 s. Blocks; call on `queue`.
    private func resume(_ saved: SavedSession, err: inout [CChar]) -> (OpaquePointer?, Int32) {
        guard let s = newSession(server: server) else { return (nil, -1) }
        let token = UUID()
        sessionLock.withLock { _resumeToken = token }
        // After 30 s, and every second after that until ocb_resume returns: one abort may
        // only end the attempt on one of the server's addresses (see connectWithDeadline).
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 30, repeating: 1)
        var logged = false
        timer.setEventHandler { [weak self] in
            guard let self else { return timer.cancel() }
            let stuck = self.sessionLock.withLock {
                guard self._resumeToken == token, let s = self.session else { return false }
                ocb_detach(s) // fails the attempt, leaving the server's session open
                return true
            }
            guard stuck else { return timer.cancel() }
            if !logged { self.log("Rejoining is taking too long; giving up on this attempt") }
            logged = true
        }
        timer.resume()
        defer { timer.cancel() }
        let result = ocb_resume(s, saved.url, saved.cookie, saved.dnsName, saved.ip, &err, err.count)
        sessionLock.withLock { _resumeToken = nil }
        if result == 0 { return (s, 0) }
        log("Couldn't rejoin the session: \(String(cString: err))")
        freeSession()
        return (nil, result)
    }

    /// Bound network waits without counting time spent presenting a form or certificate.
    /// Once a form arrives, timeouts fail the attempt without replaying the login.
    private func connectWithDeadline(_ s: OpaquePointer, err: inout [CChar]) -> (Int32, timedOut: Bool) {
        let token = UUID()
        sessionLock.withLock {
            _loginToken = token
            _loginTimedOut = false
            networkDeadline = .now() + 20
        }
        let start = DispatchTime.now()
        // After 20 s, and every second after that until ocb_connect returns.
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: start + 20, repeating: 1)
        var logged = false
        timer.setEventHandler { [weak self] in
            guard let self else { return timer.cancel() }
            let (current, aborted) = self.sessionLock.withLock {
                guard self._loginToken == token, let s = self.session else { return (false, false) }
                guard self.prompt == nil, DispatchTime.now() >= self.networkDeadline else { return (true, false) }
                if ocb_cancel_unless_answered(s) { return (true, true) } // password not sent
                if !self._loginTimedOut {
                    self._loginTimedOut = true
                    ocb_cancel(s) // no cookie yet, so nothing to log out of
                }
                return (true, false)
            }
            guard current else { return timer.cancel() } // ocb_connect returned
            if aborted, !logged {
                self.log("The VPN server didn't answer within 20 s")
                logged = true
            }
        }
        timer.resume()
        defer { timer.cancel() }
        let result = ocb_connect(s, &err, err.count)
        let timedOut = sessionLock.withLock {
            _loginToken = nil
            return _loginTimedOut
        }
        if timedOut { log("The VPN server timed out during sign-in", isError: true) }
        return (result, timedOut && result != 0)
    }

    /// Waits, returning early (false) if the tunnel is stopping.
    private func sleepUnlessStopping(_ seconds: Double) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if stopping { return false }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return !stopping
    }

    /// Whether this stop is someone turning the VPN off, as opposed to iOS stopping it
    /// for now. Another VPN taking over (superceded) keeps the session, so it can be
    /// rejoined once that one is done.
    private static func endsSession(_ reason: NEProviderStopReason) -> Bool {
        switch reason {
        case .userInitiated, .userLogout, .userSwitch, .configurationDisabled, .configurationRemoved,
             .providerDisabled, .authenticationCanceled:
            true
        default:
            false
        }
    }

    private static func describe(_ reason: NEProviderStopReason) -> String {
        switch reason {
        case .none: "no reason"
        case .userInitiated: "turned off"
        case .providerFailed: "the VPN extension failed"
        case .noNetworkAvailable: "no network"
        case .unrecoverableNetworkChange: "network change"
        case .providerDisabled: "VPN extension disabled"
        case .authenticationCanceled: "login cancelled"
        case .configurationFailed: "configuration failed"
        case .idleTimeout: "idle"
        case .configurationDisabled: "VPN configuration disabled"
        case .configurationRemoved: "VPN configuration removed"
        case .superceded: "another VPN took over"
        case .userLogout: "user logged out"
        case .userSwitch: "user switched"
        case .connectionFailed: "connection failed"
        case .sleep: "sleep"
        case .appUpdate: "app update"
        case .internalError: "iOS internal error"
        @unknown default: "reason \(reason.rawValue)"
        }
    }

    private static func describe(_ type: NWInterface.InterfaceType?) -> String {
        switch type {
        case .wifi: "Wi-Fi"
        case .cellular: "cellular"
        case .wiredEthernet: "Ethernet"
        default: "other"
        }
    }

    /// Frees the OpenConnect session, leaving the tunnel up.
    private func freeSession() {
        sessionLock.withLock {
            if let s = session { ocb_free(s) }
            session = nil
        }
    }

    private func finishSession() {
        pathMonitor?.cancel()
        pathMonitor = nil
        lastNetwork = nil
        watchdog?.cancel()
        watchdog = nil
        reconnectingSince = nil
        downWhileOnline = 0
        givingUp = false
        pendingReconnect?.cancel()
        pendingReconnect = nil
        pendingRejoin?.cancel()
        pendingRejoin = nil
        endReason = nil
        installedKey = nil
        gatewaySettings = nil
        serviceRoutes = []
        savedDirectRoutes = []
        wanted = nil
        applyingSettings = false
        tunFD = -1
        freeSession()
        if let folder = credentialDirectory { try? FileManager.default.removeItem(at: folder) }
        credentialDirectory = nil
    }

    /// Runs the tunnel on `s` until it ends, then rejoins the session on a new one.
    private func run(_ s: OpaquePointer) {
        let fd = tunFD
        Thread {
            let result = ocb_run(s, fd, Self.reconnectTimeout) // blocks until cancelled or the connection ends
            self.queue.async { self.connectionEnded(s, result: result) }
        }.start()
    }

    /// OpenConnect's connection ended: it gave up retrying, the server refused or ended
    /// it, or we aborted it. Unless you're disconnecting, that doesn't end the VPN:
    /// rejoining the session settles whether the server still has it. If it does, the
    /// tunnel carries on, as Cisco's client does, with no Duo; if the server answers
    /// that it's over, only then does the VPN stop and wait for you to tap Connect.
    private func connectionEnded(_ s: OpaquePointer, result: Int32) {
        guard session == s else { return }
        let reason = endReason
        endReason = nil
        freeSession()
        if stopping { return finishSession() }
        if givingUp { return giveUp() }
        log("The connection ended (\(reason ?? String(cString: strerror(-result)))); rejoining the session")
        scheduleRejoin()
    }

    /// Rejoin right away the first time; back off while it keeps failing or dropping.
    private func scheduleRejoin() {
        pendingRejoin?.cancel()
        if Date().timeIntervalSince(lastRejoin) > 120 { rejoinTries = 0 }
        let delay = rejoinTries == 0 ? 0 : min(5 * pow(2, Double(rejoinTries - 1)), 60)
        rejoinTries += 1
        if delay > 0 { log("Trying to rejoin again in \(Int(delay)) s") }
        let work = DispatchWorkItem { [weak self] in self?.rejoin() }
        pendingRejoin = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Rejoins the session on a new OpenConnect session, on the same tunnel, which
    /// stays up meanwhile ("Reconnecting…"; traffic waits rather than bypassing the
    /// VPN). Keeps trying, straight away after a network change, until it's back, the
    /// server says the session has ended, or you disconnect.
    private func rejoin() {
        pendingRejoin = nil
        guard !stopping, tunFD >= 0 else { return finishSession() }
        guard session == nil else { return }
        reconnecting()
        lastRejoin = Date()
        guard let saved = savedSession() else {
            // Can't read it before the first unlock after a restart; it may still be valid.
            if KeychainItem.isLocked(SavedSessionItem.account) { return scheduleRejoin() }
            return end("The VPN session has ended. Tap Connect in \(AppConfig.displayName) to log in again.")
        }
        var err = [CChar](repeating: 0, count: 512)
        let (s, result) = resume(saved, err: &err)
        // Saved before checking for a stop, so a Disconnect meanwhile can't have its
        // logout undone: either it clears the session after this, or we do below.
        if let s { saveSession(s, rejoined: saved) }
        if stopping {
            if sessionLock.withLock({ _logOutOnStop }) { SessionStore.clear() }
            return finishSession()
        }
        guard let s else {
            if result == OCB_SESSION_ENDED {
                SessionStore.clear()
                return end("The server has ended your VPN session. Tap Connect to log in again.")
            }
            return scheduleRejoin()
        }
        log("Rejoined the session")
        var cfg = ocb_config()
        let config = ocb_get_config(s, &cfg) == 0
            ? cfg.key.map { (key: String(cString: $0), settings: self.networkSettings(cfg)) } : nil
        ocb_config_free(&cfg)
        reconnected(config) // as after OpenConnect's own reconnects: apply any new settings
        run(s)
    }

    /// Stops the VPN. Call with no OpenConnect session running.
    private func end(_ message: String) {
        finishSession()
        RunMarker.clear()
        VPNQuickControl.reloadControl()
        cancelTunnelWithError(failure(message))
        VPNQuickControl.reloadControl()
    }

    /// On a network change, reconnect right away with the existing session
    /// instead of waiting for the old connection to time out. Like Cisco's
    /// client, this doesn't log in again, so there's no Duo push.
    private func watchNetwork() {
        guard tunFD >= 0, pathMonitor == nil else { return }
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback]) // skip our own tunnel
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.tunFD >= 0 else { return }
            // The first interface is the one in use. Its name alone misses Wi-Fi → Wi-Fi
            // (both en0); the gateway differs.
            let network = path.status != .satisfied ? "offline"
                : ([path.availableInterfaces.first?.name ?? ""] + path.gateways.map { "\($0)" }.sorted()).joined(separator: ",")
            defer { self.lastNetwork = network }
            guard let last = self.lastNetwork, last != network else { return }
            self.log(network == "offline" ? "Network lost" : "Network changed (\(Self.describe(path.availableInterfaces.first?.type)))")
            self.reconnecting()
            guard network != "offline" else { return }
            // Path updates come in bursts (interface, then gateways); reconnect once,
            // after they settle. Each reconnect is a new tunnel on the server, so extra
            // ones only add churn.
            self.pendingReconnect?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.tunFD >= 0, !self.stopping else { return }
                if let rejoin = self.pendingRejoin {
                    rejoin.cancel()
                    self.rejoinTries = 0
                    self.log("Rejoining the session on the new network")
                    self.rejoin()
                } else if self.session != nil {
                    self.log("Reconnecting with the existing session")
                    self.kickReconnect()
                }
            }
            self.pendingReconnect = work
            self.queue.asyncAfter(deadline: .now() + 2, execute: work)
        }
        pathMonitor = monitor
        monitor.start(queue: queue)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in self?.checkReconnect() }
        timer.resume()
        watchdog = timer
    }

    /// `attempt`: OpenConnect is starting a connection attempt, so the watchdog
    /// shouldn't abort it for another minute.
    private func reconnecting(attempt: Bool = false) {
        reasserting = true
        reconnectEpoch += 1
        if reconnectingSince == nil {
            reconnectingSince = Date()
            downWhileOnline = 0
            lastDownCheck = Self.awakeNow
            lastReconnectKick = Date() // give the attempt underway, or about to be kicked, its minute
        }
        if attempt { lastReconnectKick = Date() }
    }

    /// OpenConnect is back up. The server may have assigned new tunnel settings,
    /// typically a new address because it hadn't yet noticed the old connection drop.
    /// The session is still valid, so apply them instead of ending it. Reconnecting
    /// is over once the tunnel has the newest settings.
    private func reconnected(_ config: (key: String, settings: NEPacketTunnelNetworkSettings)?) {
        guard session != nil else { return }
        lastReconnectKick = Date() // it's up: don't let the watchdog drop it while settings apply
        if let config {
            wanted = WantedSettings(key: config.key, settings: config.settings, epoch: reconnectEpoch)
        } else if !applyingSettings {
            return finishReconnect(epoch: reconnectEpoch) // couldn't read settings; keep the current ones
        } else if let w = wanted {
            wanted = WantedSettings(key: w.key, settings: w.settings, epoch: reconnectEpoch)
        }
        if !applyingSettings { applyWantedSettings() }
    }

    private func applyWantedSettings() {
        guard session != nil, let want = wanted else { return }
        guard want.key != installedKey else {
            wanted = nil
            return finishReconnect(epoch: want.epoch)
        }
        log("Applying new tunnel settings from the server")
        applyingSettings = true
        setTunnelNetworkSettings(settings(want.settings, adding: serviceRoutes.union(savedDirectRoutes))) { error in
            self.queue.async {
                self.applyingSettings = false
                if error == nil {
                    self.installedKey = want.key
                    self.gatewaySettings = want.settings
                    let addresses = (want.settings.ipv4Settings?.addresses ?? []) +
                        (want.settings.ipv6Settings?.addresses ?? []).filter { $0 != "fd00:ca::1" }
                    let protected = self.protectedRoutes(in: want.settings).map(\.address)
                    self.sessionLock.withLock {
                        self.snapshot?.address = addresses.joined(separator: " · ")
                        self.snapshot?.protectedRouteAddresses = protected
                    }
                }
                guard let s = self.session else { return } // between connections: the rejoin applies its own
                if let newer = self.wanted, newer.epoch != want.epoch || newer.key != want.key {
                    return self.applyWantedSettings() // the server sent newer settings meanwhile
                }
                self.wanted = nil
                guard want.epoch == self.reconnectEpoch else { return } // a newer reconnect will apply its own
                if let error {
                    // Try again on a new connection, keeping the session.
                    self.endReason = "couldn't apply new VPN settings: \(error.localizedDescription)"
                    ocb_detach(s)
                } else {
                    self.finishReconnect(epoch: want.epoch)
                }
            }
        }
    }

    /// Clears "Reconnecting…" unless another reconnect has started since.
    private func finishReconnect(epoch: Int) {
        guard epoch == reconnectEpoch else { return }
        if reconnectingSince != nil { log("Back up") }
        reasserting = false
        reconnectingSince = nil
        downWhileOnline = 0
    }

    /// Drop the current connection and reconnect now with the existing session.
    private func kickReconnect() {
        guard let s = session else { return }
        lastReconnectKick = Date()
        reconnectEpoch += 1
        ocb_reconnect(s)
    }

    /// Every 10 s. OpenConnect's retry timeout only counts its sleeps, and a connect or
    /// TLS handshake can hang with no timeout. While reconnecting, retry a minute after
    /// the latest attempt started (not sooner: that would abort it). Not while offline:
    /// the network coming back starts an attempt.
    private func checkReconnect() {
        // By the clock, since a rejoin attempt blocks `queue` and ticks are skipped. Only
        // time awake counts: a phone asleep overnight can't reconnect until it wakes, and
        // the hours it slept mustn't add up to giving up a session the server still has.
        let now = Self.awakeNow
        let elapsed = now - lastDownCheck
        lastDownCheck = now
        guard reconnectingSince != nil, lastNetwork != "offline", !givingUp else { return }
        downWhileOnline += elapsed
        if downWhileOnline >= Self.giveUpAfter {
            log("Couldn't reach the VPN server in \(Int(Self.giveUpAfter / 60)) minutes; stopping")
            givingUp = true
            // Ends the connection without logging out; connectionEnded then stops.
            guard let s = session else { return giveUp() }
            return ocb_detach(s)
        }
        if session != nil, Date().timeIntervalSince(lastReconnectKick) >= 60 { kickReconnect() }
    }

    /// Seconds the phone has been awake since it started. Unlike Date, it stands still
    /// while the phone sleeps (mach_absolute_time).
    private static var awakeNow: TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    /// Stops the VPN, keeping the session: if the server still has it once it can be
    /// reached, Stay Connected or the next Connect rejoins it without Duo.
    private func giveUp() {
        end("Couldn't reach the VPN server for \(Int(Self.giveUpAfter / 60)) minutes. Tap Connect to try again.")
    }

    /// What rejoining the last session takes: the server's address after any redirects,
    /// and its session cookie. In the Keychain, on this device only, since the cookie
    /// works like a password until the session ends. Cleared on logout and once the
    /// server ends the session.
    private struct SavedSession: Codable {
        let server, url, cookie: String
        let profileID: UUID
        let dnsName, ip: String? // the server's name and the address the session is on
    }

    private enum SessionStore {
        static func load() -> SavedSession? {
            KeychainItem.read(SavedSessionItem.account).flatMap { try? JSONDecoder().decode(SavedSession.self, from: Data($0.utf8)) }
        }
        static func save(_ session: SavedSession) {
            guard let data = try? JSONEncoder().encode(session) else { return }
            KeychainItem.save(String(decoding: data, as: UTF8.self), as: SavedSessionItem.account)
        }
        static func clear() { KeychainItem.delete(SavedSessionItem.account) }
    }

    /// Whether the tunnel is up, kept across launches of the extension, so the next start
    /// can tell when the last run ended without stopping (see startTunnel).
    private enum RunMarker {
        private static let account = "running"
        static var isSet: Bool { KeychainItem.read(account) != nil }
        static func set() { KeychainItem.save("1", as: account) }
        static func clear() { KeychainItem.delete(account) }
    }

    private func failure(_ message: String) -> NSError {
        log("Failed: \(message)", isError: true)
        ActivityLog.flush() // iOS may end this process right after
        return NSError(domain: AppConfig.bundleID, code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// OpenConnect's INFO-level messages and our own; never contains typed input.
    private func log(_ message: String, isError: Bool = false) {
        logger.log("\(message, privacy: .public)")
        // Not the retry countdowns, which would push out what led up to them.
        if !message.hasPrefix("sleep ") { ActivityLog.add(message, isError: isError) }
        else if KeychainItem.read("verbose-diagnostics") == "1" { ActivityLog.add(message) }
    }

    private func networkSettings(_ cfg: ocb_config) -> NEPacketTunnelNetworkSettings {
        let routing = profile.routing
        func str(_ p: UnsafeMutablePointer<CChar>?) -> String? { p.map { String(cString: $0) } }
        func lines(_ p: UnsafeMutablePointer<CChar>?) -> [String] {
            (str(p) ?? "").split(separator: "\n").map(String.init)
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: str(cfg.gateway) ?? server)
        let custom = routing.custom ? routing.routes : nil
        let includes = lines(cfg.split_includes)
        let tunnelAll = custom == nil && includes.isEmpty
        let dns = [cfg.dns.0, cfg.dns.1, cfg.dns.2].compactMap(str)
        let dnsRoutes = custom != nil && routing.vpnDNS ? dns.compactMap(VPNSubnet.init) : []
        let selected = (custom ?? []) + dnsRoutes
        let gatewayDNSHosts = chinaRoutes == nil ? [] : dns.compactMap(VPNSubnet.init)
        let dnsHostSet = Set(gatewayDNSHosts)
        let gatewayExclusions = lines(cfg.split_excludes)
        func v4Route(_ subnet: VPNSubnet) -> NEIPv4Route? {
            Self.ipv4Route("\(subnet.address)/\(subnet.prefix)")
        }
        func v6Route(_ subnet: VPNSubnet) -> NEIPv6Route {
            NEIPv6Route(destinationAddress: subnet.address, networkPrefixLength: NSNumber(value: subnet.prefix))
        }

        let v4 = NEIPv4Settings(addresses: [str(cfg.addr) ?? "0.0.0.0"], subnetMasks: [str(cfg.netmask) ?? "255.255.255.255"])
        let gatewayV4Routes: [NEIPv4Route] = tunnelAll ? [.default()] : includes.compactMap(Self.ipv4Route)
        v4.includedRoutes = custom == nil ? gatewayV4Routes + gatewayDNSHosts.filter { !$0.ipv6 }.compactMap(v4Route)
            : selected.filter { !$0.ipv6 }.compactMap(v4Route)
        let chinaV4Exclusions = (chinaRoutes?.ipv4 ?? []).filter { !dnsHostSet.contains($0) }.compactMap(v4Route)
        v4.excludedRoutes = custom == nil ? gatewayExclusions.compactMap(Self.ipv4Route) + chinaV4Exclusions : []
        settings.ipv4Settings = v4

        let chinaV6Exclusions = (chinaRoutes?.ipv6 ?? []).filter { !dnsHostSet.contains($0) }.map(v6Route)
        let gatewayV6Exclusions = gatewayExclusions.compactMap(VPNSubnet.init).filter(\.ipv6).map(v6Route)
        if let a6 = str(cfg.addr6), let slash = a6.firstIndex(of: "/"), let len = Int(a6[a6.index(after: slash)...]) {
            let v6 = NEIPv6Settings(addresses: [String(a6[..<slash])], networkPrefixLengths: [NSNumber(value: len)])
            let routes = custom == nil ? includes.compactMap(VPNSubnet.init) : selected
            let included: [NEIPv6Route] = tunnelAll ? [.default()] : routes.filter(\.ipv6).map(v6Route)
            v6.includedRoutes = included + gatewayDNSHosts.filter(\.ipv6).map(v6Route)
            if custom == nil { v6.excludedRoutes = gatewayV6Exclusions + chinaV6Exclusions }
            settings.ipv6Settings = v6
        } else if tunnelAll || selected.contains(where: \.ipv6) {
            // No IPv6 on the VPN. Route IPv6 into the tunnel anyway so it's dropped,
            // as Cisco does ("Drop All Traffic"), instead of leaking around the VPN.
            let v6 = NEIPv6Settings(addresses: ["fd00:ca::1"], networkPrefixLengths: [128])
            v6.includedRoutes = tunnelAll ? [.default()] : selected.filter(\.ipv6).map(v6Route)
            if custom == nil { v6.excludedRoutes = chinaV6Exclusions }
            settings.ipv6Settings = v6
        }

        if !dns.isEmpty, custom == nil || routing.vpnDNS {
            let d = NEDNSSettings(servers: dns)
            if let domain = str(cfg.domain) { d.searchDomains = domain.split(separator: " ").map(String.init) }
            let splitDNS = lines(cfg.split_dns)
            d.matchDomains = tunnelAll || custom != nil ? [""] : (splitDNS.isEmpty ? d.searchDomains : splitDNS)
            settings.dnsSettings = d
        }
        if cfg.mtu > 0 { settings.mtu = NSNumber(value: cfg.mtu) }
        return settings
    }

    /// "10.0.0.0/255.0.0.0" or "10.0.0.0/8" → route. IPv6 entries are skipped.
    private static func ipv4Route(_ route: String) -> NEIPv4Route? {
        let parts = route.split(separator: "/").map(String.init)
        guard parts.count == 2, !parts[0].contains(":") else { return nil }
        if parts[1].contains(".") { return NEIPv4Route(destinationAddress: parts[0], subnetMask: parts[1]) }
        guard let bits = Int(parts[1]), (0...32).contains(bits) else { return nil }
        let mask = bits == 0 ? 0 : UInt32.max << (32 - UInt32(bits))
        let dotted = [24, 16, 8, 0].map { String((mask >> UInt32($0)) & 0xff) }.joined(separator: ".")
        return NEIPv4Route(destinationAddress: parts[0], subnetMask: dotted)
    }
}
