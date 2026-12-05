#!/bin/bash
# Used only on an ephemeral macOS runner in the macos-signing environment.
set -euo pipefail
umask 077
app=${1:?app path required}
image=${2:?dmg path required}
: "${DEVELOPER_ID_P12:?Developer ID certificate missing}"
: "${DEVELOPER_ID_PASSWORD:?certificate password missing}"
: "${NOTARY_KEY_P8:?App Store Connect team key missing}"
: "${NOTARY_KEY_ID:?key ID missing}"
: "${NOTARY_ISSUER_ID:?issuer ID missing}"

work=$(mktemp -d)
keychain="$work/signing.keychain-db"
password=$(openssl rand -hex 32)
cleanup() {
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -r "$work"
}
trap cleanup EXIT
printf '%s' "$DEVELOPER_ID_P12" | base64 -D >"$work/identity.p12"
printf '%s' "$NOTARY_KEY_P8" >"$work/AuthKey.p8"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 14400 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/identity.p12" -k "$keychain" -P "$DEVELOPER_ID_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
identity=$(security find-identity -v -p codesigning "$keychain" | awk '/"Developer ID Application:/ {print $2}')
[[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "Expected one Developer ID Application identity" >&2; exit 1; }
unset DEVELOPER_ID_P12 DEVELOPER_ID_PASSWORD NOTARY_KEY_P8 password
notarize() {
    xcrun notarytool submit "$1" --key "$work/AuthKey.p8" --key-id "$NOTARY_KEY_ID" \
        --issuer "$NOTARY_ISSUER_ID" --wait --timeout 60m --output-format json >"$work/notary.json"
    if ! jq -e '.status == "Accepted"' "$work/notary.json" >/dev/null; then
        jq '{id,status,message}' "$work/notary.json" >&2
        return 1
    fi
}

scripts/macos/sign-app.sh "$app" "$identity"
ditto -c -k --keepParent "$app" "$work/app.zip"
notarize "$work/app.zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"

scripts/macos/make-dmg.sh "$app" "$image"
codesign --force --timestamp --sign "$identity" "$image"
notarize "$image"
xcrun stapler staple "$image"
xcrun stapler validate "$image"
spctl --assess --type open --context context:primary-signature --verbose "$image"
