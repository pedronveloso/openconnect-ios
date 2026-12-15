import AppIntents
import SwiftUI
import WidgetKit

@main
struct PNVTunnelControls: WidgetBundle {
    var body: some Widget {
        VPNControl()
        VPNLoginControl()
    }
}

struct VPNControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: AppConfig.controlKind, provider: Provider()) { isOn in
            ControlWidgetToggle("PNV Tunnel", isOn: isOn, action: SetVPNIntent()) { on in
                Label(on ? "Connected" : "Off", systemImage: on ? "network" : "network.slash")
            }
        }
        .displayName("PNV Tunnel")
        .description("Disconnect or resume the current session.")
    }

    struct Provider: ControlValueProvider {
        var previewValue: Bool { false }
        func currentValue() async throws -> Bool { await VPNQuickControl.isOn() }
    }
}

struct VPNLoginControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: AppConfig.controlKind + ".login") {
            ControlWidgetButton(action: OpenVPNLogin()) {
                Label("PNV Tunnel sign-in", systemImage: "network")
            }
        }
        .displayName("PNV Tunnel sign-in")
        .description("Open the app for an interactive VPN login.")
    }
}

struct SetVPNIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set PNV Tunnel"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Connected")
    var value: Bool

    func perform() async throws -> some IntentResult {
        if value, !SavedSessionItem.exists, #available(iOS 26.0, *) {
            KeychainItem.save("1", as: "open-for-login")
            do {
                try await continueInForeground(alwaysConfirm: false)
            } catch {
                KeychainItem.delete("open-for-login")
                throw error
            }
        } else {
            try await VPNQuickControl.set(value)
        }
        return .result()
    }
}

struct OpenVPNLogin: AppIntent {
    static let title: LocalizedStringResource = "Open PNV Tunnel sign-in"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    func perform() async throws -> some IntentResult { .result() }
}
