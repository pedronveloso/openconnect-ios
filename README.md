# OpenConnect for iPhone

A personal iOS client for Cisco AnyConnect gateways, based on [ConnectAnytime for iOS](https://github.com/muunkk/connectanytime-ios). The home screen follows the companion Android app, with native iOS navigation, profile switching, inline login, connection statistics, and logs.

Add a server by address, select a bundled CyberFly list, or preview an AnyConnect XML server list from Files or an HTTPS URL. Each profile has its own routing and sign-in settings. The app uses the iOS trust store and can use an imported CA certificate, a client certificate, or TOTP when configured. The Keychain stores credential data and resumable sessions on the device. Shareable diagnostics omit credential details.

Control Center and Shortcuts can resume an existing session. Open the app to start a fresh sign-in. Changes to server or destination routing settings apply on the next connection.

[Website](https://tunnel.pnvdigital.com/) · [Privacy Policy](https://tunnel.pnvdigital.com/privacy/)

## Build

Requires Xcode with the iOS SDK, XcodeGen, and pkg-config. The current dependency build targets an arm64 iPhone, with iOS 18.4 as the minimum deployment version.

```sh
Vendor/build-deps.sh
xcodegen generate
xcodebuild -scheme ConnectAnytime -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

To install and test on an iPhone, configure a development team in the ignored `Config/Local.xcconfig` and set bundle identifiers and the shared Keychain group for that team. Keep the app, tunnel, widget, and shared control identifiers consistent. For certificate tests, use a known development gateway and verify the certificate fingerprint independently before accepting it.

## License

The original ConnectAnytime app uses the MIT license. The build script compiles and statically links OpenConnect (LGPL-2.1) and OpenSSL (Apache-2.0). The OpenConnect changes are in `Vendor/patches`.
