#!/bin/bash
set -euo pipefail

usage() {
    echo "Usage: scripts/testflight.sh <build-number>" >&2
}

if [[ ${1:-} == --help ]]; then
    usage
    exit 0
fi
if [[ $# -ne 1 || ! $1 =~ ^[1-9][0-9]*$ ]]; then
    usage
    exit 2
fi

build_number=$1
cd -- "$(dirname -- "$0")/.."

xcodegen generate
settings=$(xcodebuild -project PNVTunnel.xcodeproj -target PNVTunnel -configuration Release -sdk iphoneos -showBuildSettings -json)
team=$(printf '%s' "$settings" | plutil -extract 0.buildSettings.DEVELOPMENT_TEAM raw - 2>/dev/null || true)
if [[ -z $team ]]; then
    echo "Set DEVELOPMENT_TEAM in Config/Local.xcconfig to the Apple Developer team ID." >&2
    exit 1
fi
version=$(printf '%s' "$settings" | plutil -extract 0.buildSettings.MARKETING_VERSION raw -)

Vendor/build-deps.sh

mkdir -p build/testflight
output=$(mktemp -d "$PWD/build/testflight/$version-$build_number.XXXXXX")
archive="$output/PNVTunnel.xcarchive"
{
    printf 'Version %s (%s)\n' "$version" "$build_number"
    printf 'Source revision %s\n' "$(git rev-parse HEAD)"
    git status --short
} > "$output/source-revision.txt"

xcodebuild -project PNVTunnel.xcodeproj -scheme PNVTunnel -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$archive" -allowProvisioningUpdates \
    CURRENT_PROJECT_VERSION="$build_number" archive

app="$archive/Products/Applications/PNVTunnel.app"
app_id=$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")
group=$(plutil -extract KeychainGroup raw "$app/Info.plist")
if [[ $group != ?*."$app_id".shared ]]; then
    echo "The archive is missing its signing-team Keychain prefix." >&2
    exit 1
fi
for bundle in "$app" "$app"/PlugIns/*.appex; do
    bundle_group=$(plutil -extract KeychainGroup raw "$bundle/Info.plist")
    signed_group=$(codesign -d --entitlements - --xml "$bundle" 2>/dev/null |
        plutil -extract keychain-access-groups.0 raw -)
    if [[ $bundle_group != "$group" || $signed_group != "$group" ]]; then
        echo "Keychain sharing in the signed archive does not match for $(basename "$bundle")." >&2
        exit 1
    fi
done
codesign --verify --deep --strict "$app"

xcodebuild -exportArchive -archivePath "$archive" -exportPath "$output/export" \
    -exportOptionsPlist Config/ExportOptions-TestFlight.plist -allowProvisioningUpdates

printf '\nArchive: %s\nExport directory: %s\n' "$archive" "$output/export"
