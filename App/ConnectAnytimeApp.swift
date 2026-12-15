import AppIntents
import SwiftUI

@main
struct PNVTunnelApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(VPNController.shared)
        }
    }
}

// MARK: - Shortcuts, Siri, Action button

struct ConnectVPNIntent: AppIntent {
    static let title: LocalizedStringResource = "Connect PNV Tunnel"
    static let openAppWhenRun = true
    // Require Face ID / passcode when run from the lock screen or Siri on a locked phone.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    func perform() async throws -> some IntentResult {
        await VPNController.shared.load()
        await VPNController.shared.connect()
        return .result()
    }
}

struct DisconnectVPNIntent: AppIntent {
    static let title: LocalizedStringResource = "Disconnect PNV Tunnel"
    // Require Face ID / passcode when run from the lock screen or Siri on a locked phone.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    func perform() async throws -> some IntentResult {
        await VPNController.shared.load()
        await VPNController.shared.disconnect()
        return .result()
    }
}

struct ToggleVPNIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle PNV Tunnel"
    static let openAppWhenRun = true
    // Require Face ID / passcode when run from the lock screen or Siri on a locked phone.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    func perform() async throws -> some IntentResult {
        await VPNController.shared.toggle()
        return .result()
    }
}

struct PNVTunnelShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ToggleVPNIntent(), phrases: ["Toggle \(.applicationName)"],
                    shortTitle: "Toggle PNV Tunnel", systemImageName: "network")
        AppShortcut(intent: ConnectVPNIntent(), phrases: ["Connect \(.applicationName)"],
                    shortTitle: "Connect PNV Tunnel", systemImageName: "network")
        AppShortcut(intent: DisconnectVPNIntent(), phrases: ["Disconnect \(.applicationName)"],
                    shortTitle: "Disconnect PNV Tunnel", systemImageName: "network.slash")
    }
}
