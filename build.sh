#!/bin/bash
# Builds MouseHerdr.app and (with "install") copies it to /Applications and starts it.
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  echo "Usage: ./build.sh [install]"
  echo "Builds dist/MouseHerdr.app. With install, copies it to /Applications and starts it."
  echo "Set SIGNING=adhoc for a disposable test build that does not create a keychain."
  echo "Set UNIVERSAL=1 to build for both Apple silicon and Intel."
  echo "Set VERSION and BUILD_NUMBER to stamp a release (defaults: the VERSION file, and 1)."
}

if [ "$#" -gt 1 ]; then usage >&2; exit 2; fi
case "${1:-}" in
  ""|install) ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

if [ "$(uname -s)" != Darwin ]; then
  echo "MouseHerdr requires macOS." >&2
  exit 1
fi

# The app's identifier. macOS ties permissions and settings to it, so keep it stable once chosen.
# Put BUNDLE_ID=your.own.id in local.env (not committed) to use your own.
# shellcheck source=/dev/null
[ -f local.env ] && source local.env
BUNDLE_ID="${BUNDLE_ID:-dev.mouseherdr.app}"
SIGNING="${SIGNING:-local}"
# UNIVERSAL=1 builds one app that runs on both Apple silicon and Intel Macs.
BUILD_FLAGS=(-c release)
if [ "${UNIVERSAL:-0}" = 1 ]; then BUILD_FLAGS+=(--arch arm64 --arch x86_64); fi
if [[ ! "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
  echo "BUNDLE_ID must be a reverse-domain identifier, such as dev.mouseherdr.app." >&2
  exit 2
fi
case "$SIGNING" in
  local|adhoc) ;;
  *) echo "SIGNING must be local or adhoc." >&2; exit 2 ;;
esac

# The version shown in Finder. Releases pass their own; local builds use the VERSION file.
if [ -z "${VERSION:-}" ]; then
  if [ -f VERSION ]; then VERSION="$(tr -d '[:space:]' < VERSION)"; else VERSION=1.0; fi
fi
BUILD_NUMBER="${BUILD_NUMBER:-1}"
RELEASE_BUILD="${RELEASE_BUILD:-0}"
case "$RELEASE_BUILD" in
  0) RELEASE_PLIST=false ;;
  1) RELEASE_PLIST=true ;;
  *) echo "RELEASE_BUILD must be 0 or 1." >&2; exit 2 ;;
esac
if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
  echo "VERSION must look like 1.0 or 1.0.3." >&2
  exit 2
fi
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "BUILD_NUMBER must be a whole number." >&2
  exit 2
fi

APP="dist/MouseHerdr.app"
# Keep the compiler's exit status and diagnostics. A previous binary may still exist after failure.
swift build "${BUILD_FLAGS[@]}"
BIN="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)/MouseHerdr"
[ -x "$BIN" ] || { echo "Build did not produce MouseHerdr." >&2; exit 1; }
ICON="Resources/AppIcon.png"
[ -s "$ICON" ] || { echo "Missing $ICON. Restore it from the repository." >&2; exit 1; }

# Where the build comes from, shown beside the version in the window: the commit, with a + when
# tracked files had been changed since, and the branch. Left empty outside a Git checkout.
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || true)"
BRANCH="$(git symbolic-ref --short -q HEAD 2>/dev/null || true)"
if [ -n "$COMMIT" ] && [ -n "$(git status --porcelain --untracked-files=no 2>/dev/null || true)" ]; then
  COMMIT="$COMMIT+"
fi
# Only what is safe to write into the property list as it is.
[[ "$COMMIT" =~ ^[0-9a-f]+\+?$ ]] || COMMIT=""
[[ "$BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || BRANCH=""

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MouseHerdr"
# SwiftPM links Sparkle but does not embed it in this hand-built app bundle.
SPARKLE=".build/artifacts/sparkle/Sparkle"
FRAMEWORK="$SPARKLE/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
[ -d "$FRAMEWORK" ] || { echo "Missing resolved Sparkle framework." >&2; exit 1; }
mkdir -p "$APP/Contents/Frameworks"
ditto "$FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"
cp "$SPARKLE/LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"
cp "${RELEASE_NOTES_FILE:-Resources/ReleaseNotes.md}" "$APP/Contents/Resources/ReleaseNotes.md"
SPARKLE_KEY="$(tr -d '[:space:]' < Resources/SparklePublicKey.txt)"
if [[ ! "$SPARKLE_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
  echo "Invalid Sparkle public key." >&2; exit 1
fi

# Use tracked artwork so packaging works without a Metal-capable graphics device.
ICONSET="dist/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ICON" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$ICON" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>MouseHerdr</string>
  <key>CFBundleDisplayName</key><string>MouseHerdr</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>MouseHerdr</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>MouseHerdrCommit</key><string>${COMMIT}</string>
  <key>MouseHerdrBranch</key><string>${BRANCH}</string>
  <key>MouseHerdrReleaseBuild</key><${RELEASE_PLIST}/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>SUFeedURL</key><string>https://github.com/royosherove/mouse-herdr/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key><string>${SPARKLE_KEY}</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  <key>SUSendProfileInfo</key><false/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SURequireSignedFeed</key><true/>
</dict>
</plist>
EOF

plutil -lint "$APP/Contents/Info.plist"

if [ "$SIGNING" = adhoc ]; then
  python3 scripts/bundle_signing.py "$APP" --sign -
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
elif [ -n "${SIGN_IDENTITY:-}" ]; then
  # An identity that is already in one of your keychains, such as an Apple Developer ID.
  python3 scripts/bundle_signing.py "$APP" --timestamp=none --sign "$SIGN_IDENTITY"
  codesign --force --timestamp=none --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP"
else
  # Keep a stable local identity so macOS keeps permissions across rebuilds.
  # This is a development identity, not an Apple Developer ID distribution certificate.
  KC="$PWD/signing/mouseherdr.keychain-db"
  mkdir -p signing
  chmod 700 signing
  if [ ! -f "$KC" ]; then
    (
      umask 077
      cd signing
      trap 'rm -f key.pem id.p12' EXIT
      openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout key.pem -out cert.pem \
        -subj "/CN=MouseHerdr Local Signing" \
        -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning"
      openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:mouseherdr \
        -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
      security create-keychain -p mouseherdr "$KC"
      security set-keychain-settings "$KC"
      security unlock-keychain -p mouseherdr "$KC"
      security import id.p12 -k "$KC" -P mouseherdr -T /usr/bin/codesign >/dev/null
      security set-key-partition-list -S apple-tool:,apple: -s -k mouseherdr "$KC" >/dev/null
    )
  fi

  # Use the fingerprint so another checkout's certificate with the same name cannot be chosen.
  CERT=$(security find-certificate -Z "$KC" | awk '/SHA-1 hash:/ {print $NF; exit}')
  if [[ ! "$CERT" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    echo "No signing certificate found in $KC. See README.md for signing troubleshooting." >&2
    exit 1
  fi
  # The keychain is in the search list only while signing. See the script for why.
  scripts/with_signing_keychain.sh "$KC" \
    python3 scripts/bundle_signing.py "$APP" --keychain "$KC" --sign "$CERT"
  scripts/with_signing_keychain.sh "$KC" \
    codesign --force --keychain "$KC" --sign "$CERT" --identifier "$BUNDLE_ID" "$APP"
fi
codesign --verify --deep --strict --verbose=2 "$APP"
echo "built $APP"

if [ "${1:-}" = "install" ]; then
  if [ ! -w /Applications ]; then
    echo "Cannot write to /Applications. Copy $APP there with Finder, then open it." >&2
    exit 1
  fi
  pkill -x MouseHerdr 2>/dev/null || true
  for ((attempt = 0; attempt < 50; attempt++)); do
    if ! pgrep -x MouseHerdr >/dev/null; then break; fi
    sleep 0.2
  done
  if pgrep -x MouseHerdr >/dev/null; then
    echo "MouseHerdr has not quit. Quit it manually, then run ./build.sh install again." >&2
    exit 1
  fi
  rm -rf /Applications/MouseHerdr.app
  ditto "$APP" /Applications/MouseHerdr.app
  open /Applications/MouseHerdr.app
  echo "installed and started /Applications/MouseHerdr.app"
fi
