import AppIntents
import SwiftUI
import WidgetKit

@main
struct ConnectAnytimeWidgets: WidgetBundle {
    var body: some Widget {
        VPNControl()
        VPNLoginControl()
    }
}

struct VPNControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: AppConfig.controlKind, provider: Provider()) { isOn in
            ControlWidgetToggle("VPN", isOn: isOn, action: SetVPNIntent()) { on in
                Label(on ? "Connected" : "Off", systemImage: on ? "network" : "network.slash")
            }
        }
        .displayName("VPN")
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
                Label("VPN sign-in", systemImage: "network")
            }
        }
        .displayName("VPN sign-in")
        .description("Open the app for an interactive VPN login.")
    }
}

struct SetVPNIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set VPN"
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
    static let title: LocalizedStringResource = "Open VPN sign-in"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    func perform() async throws -> some IntentResult { .result() }
}
