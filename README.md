# PNV Tunnel

PNV Tunnel is an independent iPhone VPN client by Pedro Veloso for Cisco AnyConnect gateways. It uses OpenConnect and is based on [ConnectAnytime for iOS](https://github.com/muunkk/connectanytime-ios). It is unaffiliated with Cisco and the upstream OpenConnect and ConnectAnytime projects.

Add a server by address, select a bundled CyberFly list, or preview an AnyConnect XML server list from Files or an HTTPS URL. Each profile has its own routing and sign-in settings. The app uses the iOS trust store and supports an imported CA certificate, a client certificate, or TOTP when configured. Control Center and Shortcuts can resume an existing session. Open the app to start a fresh sign-in. Changes to server or destination routing settings apply on the next connection.

[Website](https://tunnel.pnvdigital.com/) · [Privacy Policy](https://tunnel.pnvdigital.com/privacy/) · [License notices](App/Licenses)

## Mainland China routing

In a profile’s **Routing** screen, select **Mainland China goes direct**, save, and reconnect. Listed IPv4 and IPv6 destinations use the regular connection, along with individual addresses observed for Alipay, Taobao, Douyin, JD.com, QQ, and Meituan. Other destinations follow the VPN gateway’s routes, and the gateway’s DNS settings still apply. The rule applies to destination IPs across apps, so an app can use the VPN for endpoints outside the list.

The app bundles a [China Operator IP snapshot](https://github.com/gaoyifan/china-operator-ip/tree/0215340a4955a19376c4087a111cc89c61acc6de) from 14 December 2026. **Refresh mainland China routes** downloads both address families together from the upstream list. A failed refresh retains the previous list. Updated routes apply the next time you connect from the app.

## Build

Requires Xcode with the iOS SDK, XcodeGen, and pkg-config. The current dependency build targets arm64 iPhones with iOS 18.4 or later.

```sh
Vendor/build-deps.sh
xcodegen generate
xcodebuild -project PNVTunnel.xcodeproj -scheme PNVTunnel -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

## TestFlight

1. Sign in to Xcode and set `DEVELOPMENT_TEAM` in the ignored `Config/Local.xcconfig`. Use automatic signing for the app and both extensions with the same team. The bundle IDs are `com.pnvdigital.tunnel`, `com.pnvdigital.tunnel.packet-tunnel`, and `com.pnvdigital.tunnel.widgets`. The shared Keychain group is the application identifier prefix followed by `com.pnvdigital.tunnel.shared`.
2. Verify that your team can distribute the VPN client under [Apple’s VPN guidelines](https://developer.apple.com/app-store/review/guidelines/#vpn-apps). Create an App Store Connect record for the app bundle ID, confirm name availability, and set the [public Privacy Policy URL](https://tunnel.pnvdigital.com/privacy/). Confirm the export-compliance answers in App Store Connect for the OpenSSL-enabled app.
3. From the source revision you intend to distribute, run `scripts/testflight.sh 1` with the next unused build number. It generates the Xcode project, builds the pinned dependencies, and creates a signed archive and locally exported IPA under `build/testflight/`. The directory also records the source revision and working tree status. Subsequent uploads need a new build number.
4. Validate the archive in Xcode Organizer. Verify a signed build on an iPhone with an actual gateway, including the first-connection privacy notice, login, credential saving, Wi-Fi-to-cellular handoff, and Control Center. Upload the archive from Organizer when ready, then add it to the internal TestFlight group after processing. External testers need a separate group and [TestFlight App Review](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers).

The service refresh also resolves a curated hostname list based on [V2Fly Domain List Community](https://github.com/v2fly/domain-list-community/tree/ed62611d7bee44136a630e233c29e4cd07cf155c/data). In **Test routes**, use **Add direct route** or **Add all to direct routes** on results marked **Through VPN**. The app saves the observed IP and, where available, the hostname for the active profile. Manage these exceptions in **Routing → Saved direct routes**.

## License notices and rebuilding

The original ConnectAnytime app uses the MIT license. PNV Tunnel statically links OpenConnect (LGPL-2.1) and OpenSSL (Apache-2.0). Their notices are bundled in the app under **About → Credits & Licenses → License notices**.

To rebuild or relink a distributed version, check out the source revision recorded with that build. `Vendor/build-deps.sh` names and verifies the exact upstream tarballs and applies the OpenConnect changes in `Vendor/patches`. To substitute a modified OpenConnect library, apply your changes to that source, compile it for arm64 iOS using the same settings, and replace `Vendor/out/lib/libopenconnect.a` and its public headers with the matching outputs. Regenerate and build `PNVTunnel` as above to relink the packet tunnel. Install the rebuilt app with your own Apple Developer signing team and unique bundle IDs by updating the base bundle ID in `project.yml`.
