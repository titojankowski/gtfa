#!/bin/bash
# Build, Developer ID-sign, notarize, and staple GTFA for distribution outside
# the App Store. Produces a notarized dist/GTFA.app and dist/GTFA.app.zip that
# open on any Mac with no Gatekeeper warning.
#
# Requires:
#   - A "Developer ID Application" certificate in the keychain.
#   - A stored notarytool credential profile (see NOTARY_PROFILE below), created
#     once with:  xcrun notarytool store-credentials "<name>" --key <p8> \
#                    --key-id <id> --issuer <issuer-uuid>
set -e
cd "$(dirname "$0")"

SIGN_ID="Developer ID Application: Tito Jankowski (SZH6LXU26P)"
NOTARY_PROFILE="GTFA-notary"
APP="dist/GTFA.app"

echo "==> Building app bundle"
./build_app.sh >/dev/null

echo "==> Signing with hardened runtime + secure timestamp"
# Sign the inner executable first, then the bundle.
codesign --force --options runtime --timestamp \
  --sign "$SIGN_ID" "$APP/Contents/MacOS/GTFA"
codesign --force --options runtime --timestamp \
  --sign "$SIGN_ID" "$APP"
codesign --verify --strict --verbose=2 "$APP"

echo "==> Zipping for notarization"
rm -f dist/GTFA.app.zip
ditto -c -k --sequesterRsrc --keepParent "$APP" dist/GTFA.app.zip

echo "==> Submitting to Apple notary service (waits for result)"
xcrun notarytool submit dist/GTFA.app.zip \
  --keychain-profile "$NOTARY_PROFILE" --wait

echo "==> Stapling the notarization ticket to the app"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"

echo "==> Re-zipping the stapled app for distribution"
rm -f dist/GTFA.app.zip
ditto -c -k --sequesterRsrc --keepParent "$APP" dist/GTFA.app.zip

echo "Done. Notarized, stapled bundle at $APP and dist/GTFA.app.zip"
