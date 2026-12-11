#!/bin/zsh
# Archive Readymade for iOS and upload it to App Store Connect (it lands in TestFlight; nothing goes public).
#
#   meander-ios/scripts/upload.sh              archive + upload
#   meander-ios/scripts/upload.sh --no-upload  archive + export a signed .ipa to build/meander-ios-release/export
#                                              (checks signing, sends nothing)
#
# meander-ios is a submodule, but the app is built from the superproject: the bundled web app comes from
# meander/frontend + hkp-frontend, the runtime from hkp-rt. So this script works from the repo root, like
# build-ios.sh: it rebuilds the web bundle (npm run build:ios, with Node 22 from ~/.nvm when installed),
# generates the Xcode project with CMake into build/meander-ios-release, then archives and exports it.
#
# Build number: the superproject's commit count (git rev-list --count HEAD), so every commit gets a higher
# one and a build can be traced back to its commit. Override with BUILD_NUMBER=… . The version shown in
# the store is the app target's XCODE_ATTRIBUTE_MARKETING_VERSION in meander-ios/CMakeLists.txt; both are
# applied to the app and its extensions (they must match).
#
# Team: read from the Apple Development / Distribution certificates in your keychain (their subject's OU is
# the team ID), so no account detail lives in the repo. With certificates for more than one team, or none,
# set TEAM_ID=… .
#
# Sign-in: with an App Store Connect API key if these are set, else the Apple ID signed in to Xcode
# (Xcode › Settings › Accounts):
#   ASC_KEY_ID      the key's ID (App Store Connect › Users and Access › Integrations › App Store Connect API)
#   ASC_ISSUER_ID   the issuer ID shown above the key list
#   ASC_KEY_PATH    the downloaded AuthKey_<id>.p8 (default ~/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8)
# Keep the .p8 outside the repo.
#
# Refuses to run with uncommitted changes in what goes into the app (the build wouldn't match its commit);
# ALLOW_DIRTY=1 overrides.
set -euo pipefail

ios_dir="${0:A:h}/.."
ios_dir="${ios_dir:A}"
root="${ios_dir:h}"
cd "$root"

upload=1
case "${1:-}" in
  "") ;;
  --no-upload) upload=0 ;;
  *) echo "usage: meander-ios/scripts/upload.sh [--no-upload]" >&2; exit 2 ;;
esac

# What ends up in the app. Untracked files inside submodules (and anywhere) don't count.
app_paths=(meander-ios meander/frontend hkp-frontend hkp-rt 3rdparty)
if [[ -n "$(git status --porcelain --untracked-files=no --ignore-submodules=untracked -- $app_paths)" \
      && "${ALLOW_DIRTY:-0}" != 1 ]]; then
  git status --short --untracked-files=no --ignore-submodules=untracked -- $app_paths >&2
  echo "These have uncommitted changes; commit them first (or ALLOW_DIRTY=1)." >&2
  exit 1
fi

build="${BUILD_NUMBER:-$(git rev-list --count HEAD)}"
version="$(sed -n 's/^ *XCODE_ATTRIBUTE_MARKETING_VERSION *"\([^"]*\)".*/\1/p' meander-ios/CMakeLists.txt | head -1)"
[[ -n "$version" ]] || { echo "No XCODE_ATTRIBUTE_MARKETING_VERSION in meander-ios/CMakeLists.txt" >&2; exit 1; }

# The team IDs of the signing certificates in the keychain, one per line.
keychain_teams() {
  { security find-certificate -a -c "Apple Development" -p
    security find-certificate -a -c "Apple Distribution" -p
    true; } 2>/dev/null |
  awk '{ pem = pem $0 "\n" }
       /END CERTIFICATE/ { cmd = "openssl x509 -noout -subject -nameopt multiline"
                           printf "%s", pem | cmd; close(cmd); pem = "" }' |
  sed -n 's/^ *organizationalUnitName *= *//p' | sort -u
}

team="${TEAM_ID:-}"
if [[ -z "$team" ]]; then
  teams=(${(f)"$(keychain_teams)"})
  case $#teams in
    1) team="$teams[1]" ;;
    0) echo "No Apple Development/Distribution certificate in the keychain; set TEAM_ID=… (or sign in to Xcode)." >&2; exit 1 ;;
    *) echo "Certificates for several teams in the keychain ($teams); pick one with TEAM_ID=… ." >&2; exit 1 ;;
  esac
fi

auth=()
if [[ -n "${ASC_KEY_ID:-}" ]]; then
  : "${ASC_ISSUER_ID:?ASC_ISSUER_ID is needed with ASC_KEY_ID}"
  key="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"
  [[ -f "$key" ]] || { echo "API key not found: $key" >&2; exit 1; }
  auth=(-authenticationKeyPath "$key" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi

# A build dir of its own, so a release never picks up settings from the dev tree in build/meander-ios-device.
build_dir="build/meander-ios-release"
archive="$build_dir/Readymade.xcarchive"
export_dir="$build_dir/export"
export_options="$build_dir/ExportOptions.plist"
log_dir="$build_dir/logs"

echo "› Readymade iOS $version ($build), team $team, $([[ $upload == 1 ]] && echo upload || echo 'export only')"

mkdir -p "$log_dir"

# ── Web bundle ───────────────────────────────────────────────────────────────
# the newest Node 22 nvm has, put first on PATH (`nvm use` can leave a Homebrew node ahead of it)
node22=("$HOME"/.nvm/versions/node/v22.*(N/nOn))
(( $#node22 )) && path=("$node22[1]/bin" $path)
echo "› Building web app with Node $(node -v) (log: $log_dir/webapp.log)"
[[ -d meander/frontend/node_modules ]] || npm --prefix meander/frontend ci > "$log_dir/webapp.log" 2>&1
if ! npm --prefix meander/frontend run build:ios >> "$log_dir/webapp.log" 2>&1; then
  tail -30 "$log_dir/webapp.log" >&2
  echo "✗ Web app build failed; see $log_dir/webapp.log" >&2
  exit 1
fi

# ── Xcode project (same configuration as build-ios.sh device) ────────────────
vcpkg_cache="$root/.cache/vcpkg"
mkdir -p "$vcpkg_cache/binary" "$vcpkg_cache/downloads"
export VCPKG_BINARY_SOURCES="${VCPKG_BINARY_SOURCES:-clear;files,$vcpkg_cache/binary,readwrite}"
export VCPKG_DOWNLOADS="${VCPKG_DOWNLOADS:-$vcpkg_cache/downloads}"
export VCPKG_FEATURE_FLAGS="${VCPKG_FEATURE_FLAGS:-manifests,binarycaching}"

echo "› Generating Xcode project (log: $log_dir/cmake.log)"
if ! cmake -B "$build_dir" -S meander-ios -G Xcode \
  -DCMAKE_TOOLCHAIN_FILE="$root/3rdparty/vcpkg/scripts/buildsystems/vcpkg.cmake" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
  -DCMAKE_BUILD_TYPE=Release \
  -DVCPKG_TARGET_TRIPLET=arm64-ios \
  -DVCPKG_MANIFEST_DIR="$root/meander-ios" \
  -DBUILD_HKP_SAUCER=OFF \
  -DENABLE_FFMPEG=OFF > "$log_dir/cmake.log" 2>&1; then
  tail -30 "$log_dir/cmake.log" >&2
  echo "✗ CMake failed; see $log_dir/cmake.log" >&2
  exit 1
fi

# ── Archive ──────────────────────────────────────────────────────────────────
rm -rf "$archive" "$export_dir"

# the full log goes to $log_dir/archive.log; only errors on screen
echo "› Archiving (log: $log_dir/archive.log)"
if ! xcodebuild archive \
  -project "$build_dir/ReadymadeIOS.xcodeproj" -scheme ReadymadeIOS -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$archive" \
  -allowProvisioningUpdates "${auth[@]}" \
  DEVELOPMENT_TEAM="$team" \
  MARKETING_VERSION="$version" \
  CURRENT_PROJECT_VERSION="$build" > "$log_dir/archive.log" 2>&1; then
  grep -E "error:|BUILD FAILED|ARCHIVE FAILED" "$log_dir/archive.log" | head -20 >&2
  echo "✗ Archive failed; see $log_dir/archive.log" >&2
  exit 1
fi

# An archive with anything besides the app in it (a static library, a header) is a "Generic Xcode
# Archive" that cannot be exported for the App Store.
if [[ ! -d "$archive/Products/Applications/ReadymadeIOS.app" ]] || \
   [[ -n "$(find "$archive/Products" -mindepth 1 -maxdepth 1 ! -name Applications)" ]]; then
  echo "✗ The archive isn't an iOS app archive; its Products hold:" >&2
  find "$archive/Products" -maxdepth 3 >&2
  exit 1
fi

# ── Export / upload ──────────────────────────────────────────────────────────
cat > "$export_options" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$([[ $upload == 1 ]] && echo upload || echo export)</string>
  <key>teamID</key><string>$team</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
  -archivePath "$archive" -exportPath "$export_dir" -exportOptionsPlist "$export_options" \
  -allowProvisioningUpdates "${auth[@]}"

if [[ $upload == 1 ]]; then
  echo "✓ Uploaded Readymade iOS $version ($build). App Store Connect emails you when it's processed (5–30 min); then it's in TestFlight."
else
  echo "✓ Exported $(echo $export_dir/*.ipa) ($version, build $build). Nothing was uploaded."
fi
