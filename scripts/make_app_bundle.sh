#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_CONFIG="${1:-release}"
APP_NAME="${APP_NAME:-NewsApp}"
DISPLAY_NAME="${DISPLAY_NAME:-News App: RSS Reader & More}"
# Shown in the menu bar app menu and Dock. Kept separate from APP_NAME (the
# executable/bundle file name) so the user-facing name can have a space.
MENU_NAME="${MENU_NAME:-News App}"
# Defaults come from project.yml (MARKETING_VERSION / CURRENT_PROJECT_VERSION)
# so there is one place to bump. Override with APP_VERSION / BUILD_NUMBER.
project_setting() {
  sed -n -E "s/^[[:space:]]*$1:[[:space:]]*\"?([^\"]+)\"?[[:space:]]*\$/\1/p" "$ROOT_DIR/project.yml" | head -n 1
}
APP_VERSION="${APP_VERSION:-$(project_setting MARKETING_VERSION)}"
BUILD_NUMBER="${BUILD_NUMBER:-$(project_setting CURRENT_PROJECT_VERSION)}"
if [[ -z "$APP_VERSION" || -z "$BUILD_NUMBER" ]]; then
  echo "Could not read MARKETING_VERSION/CURRENT_PROJECT_VERSION from project.yml; set APP_VERSION and BUILD_NUMBER." >&2
  exit 65
fi
# Team and bundle ID default to Config/Signing.xcconfig, with
# Config/Signing.local.xcconfig (git-ignored) taking precedence. Environment
# variables BUNDLE_IDENTIFIER and TEAM_ID override both.
xcconfig_setting() {
  local value="" file
  for file in "$ROOT_DIR/Config/Signing.xcconfig" "$ROOT_DIR/Config/Signing.local.xcconfig"; do
    [[ -f "$file" ]] || continue
    local found
    found="$(sed -n -E "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*([^[:space:]]*)[[:space:]]*\$/\1/p" "$file" | tail -n 1)"
    if grep -qE "^[[:space:]]*$1[[:space:]]*=" "$file"; then value="$found"; fi
  done
  print -r -- "$value"
}
BUNDLE_IDENTIFIER="${BUNDLE_IDENTIFIER:-$(xcconfig_setting NEWSAPP_BUNDLE_ID)}"
BUNDLE_IDENTIFIER="${BUNDLE_IDENTIFIER:-com.example.newsapp}"
TEAM_ID="${TEAM_ID:-$(xcconfig_setting DEVELOPMENT_TEAM)}"
# macOS app groups are team-prefixed; without a team the shared container
# (widgets, share extension) is left out of the entitlements.
APP_GROUP_ID=""
if [[ -n "$TEAM_ID" ]]; then APP_GROUP_ID="$TEAM_ID.$BUNDLE_IDENTIFIER"; fi
CLOUDKIT_CONTAINER="iCloud.$BUNDLE_IDENTIFIER"

# Ad-hoc signing ("-") unless CODE_SIGN_IDENTITY names a real identity. A
# stable identity (e.g. your Apple Development certificate) avoids repeated
# keychain prompts, since ad-hoc signatures change on every rebuild.
CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}"
ENTITLEMENTS_FILE="${ENTITLEMENTS_FILE:-$ROOT_DIR/NewsApp.entitlements}"
PROVISIONING_PROFILE="${PROVISIONING_PROFILE:-}"
SIGNING_KEYCHAIN="${SIGNING_KEYCHAIN:-}"
UNIVERSAL="${UNIVERSAL:-0}"

# Entitlements files reference build settings ($(NEWSAPP_APP_GROUP_ID) and
# friends) that Xcode expands itself. codesign does not, so expand them here.
expand_entitlements() {
  local src="$1" dest="$2"
  sed -e "s/\$(NEWSAPP_APP_GROUP_ID)/$APP_GROUP_ID/g" \
      -e "s/\$(NEWSAPP_CLOUDKIT_CONTAINER)/$CLOUDKIT_CONTAINER/g" \
      -e "s/\$(NEWSAPP_BUNDLE_ID)/$BUNDLE_IDENTIFIER/g" "$src" > "$dest"
  if [[ -z "$APP_GROUP_ID" ]]; then
    /usr/libexec/PlistBuddy -c "Delete :com.apple.security.application-groups" "$dest" 2>/dev/null || true
  fi
}

case "$BUILD_CONFIG" in
  release)
    XCODE_BUILD_CONFIG="Release"
    ;;
  debug)
    XCODE_BUILD_CONFIG="Debug"
    ;;
  *)
    echo "Unsupported build config: $BUILD_CONFIG"
    exit 64
    ;;
esac

# Xcode builds the app and extensions together and extracts Shortcuts metadata.
# A SwiftPM executable alone omits both from distribution bundles.
xcodegen generate --spec "$ROOT_DIR/project.yml"
NATIVE_DERIVED_DATA="${NATIVE_DERIVED_DATA:-$ROOT_DIR/build/NativeDerivedData}"
native_args=(-project "$ROOT_DIR/NewsAppMac.xcodeproj" -scheme NewsApp
  -configuration "$XCODE_BUILD_CONFIG" -destination 'generic/platform=macOS'
  -derivedDataPath "$NATIVE_DERIVED_DATA" CODE_SIGNING_ALLOWED=NO
  # Debug builds otherwise put the app's code in "News App.debug.dylib", which
  # is not copied below, and the bundle dies in dyld at launch.
  ENABLE_DEBUG_DYLIB=NO
  "NEWSAPP_BUNDLE_ID=$BUNDLE_IDENTIFIER" "DEVELOPMENT_TEAM=$TEAM_ID"
  "NEWSAPP_APP_GROUP_ID=$APP_GROUP_ID" "MARKETING_VERSION=$APP_VERSION"
  "CURRENT_PROJECT_VERSION=$BUILD_NUMBER")
if [[ "$UNIVERSAL" == "1" || "$UNIVERSAL" == "true" || "$UNIVERSAL" == "YES" ]]; then
  native_args+=("ARCHS=arm64 x86_64" ONLY_ACTIVE_ARCH=NO)
else
  native_args+=("ARCHS=$(uname -m)" ONLY_ACTIVE_ARCH=YES)
fi
xcodebuild "${native_args[@]}" build
NATIVE_APP="$NATIVE_DERIVED_DATA/Build/Products/$XCODE_BUILD_CONFIG/News App.app"
BUILT_EXECUTABLE="$NATIVE_APP/Contents/MacOS/News App"

xml_escape() {
  local value="$1"
  value="${value//&/&amp;}"
  value="${value//</&lt;}"
  value="${value//>/&gt;}"
  value="${value//\"/&quot;}"
  value="${value//\'/&apos;}"
  print -r -- "$value"
}

XML_APP_NAME="$(xml_escape "$APP_NAME")"
XML_DISPLAY_NAME="$(xml_escape "$DISPLAY_NAME")"
XML_MENU_NAME="$(xml_escape "$MENU_NAME")"
XML_BUNDLE_IDENTIFIER="$(xml_escape "$BUNDLE_IDENTIFIER")"
XML_APP_VERSION="$(xml_escape "$APP_VERSION")"
XML_BUILD_NUMBER="$(xml_escape "$BUILD_NUMBER")"

APP_DIR="$ROOT_DIR/build/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"

cp "$BUILT_EXECUTABLE" "$MACOS_DIR/NewsApp"
cp -R "$NATIVE_APP/Contents/PlugIns" "$CONTENTS_DIR/PlugIns"
cp -R "$NATIVE_APP/Contents/Resources/Metadata.appintents" "$RESOURCES_DIR/Metadata.appintents"

# Compile the shared Icon Composer document. Assets.car supplies the native
# default, dark, and tinted appearances; the generated .icns remains the
# compatibility fallback on older macOS releases.
ICON_SOURCE="$ROOT_DIR/Resources/NewsAppIcon.icon"
if [ -d "$ICON_SOURCE" ]; then
  ICON_PARTIAL_INFO="$ROOT_DIR/build/NewsAppIcon-PartialInfo.plist"
  xcrun actool \
    --compile "$RESOURCES_DIR" \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --target-device mac \
    --app-icon NewsAppIcon \
    --output-partial-info-plist "$ICON_PARTIAL_INFO" \
    --warnings --notices --errors \
    "$ICON_SOURCE" >/dev/null
  echo "Compiled adaptive app icon from $(basename "$ICON_SOURCE")"
else
  echo "Missing Icon Composer source: $ICON_SOURCE"
  exit 66
fi
chmod +x "$MACOS_DIR/NewsApp"

# Copy app resources into the native macOS bundle resource directory.
cp -R "$ROOT_DIR/Sources/NewsApp/Resources/." "$RESOURCES_DIR/"

if [ -f "$ROOT_DIR/Sources/NewsApp/Resources/PrivacyInfo.xcprivacy" ]; then
  cp "$ROOT_DIR/Sources/NewsApp/Resources/PrivacyInfo.xcprivacy" "$RESOURCES_DIR/PrivacyInfo.xcprivacy"
fi

if [ -n "$PROVISIONING_PROFILE" ]; then
  if [ ! -f "$PROVISIONING_PROFILE" ]; then
    echo "Missing provisioning profile: $PROVISIONING_PROFILE"
    exit 66
  fi
  cp "$PROVISIONING_PROFILE" "$CONTENTS_DIR/embedded.provisionprofile"
fi

# Copy dynamic libraries to Frameworks folder (if any exist)
DYLIB_DIR="$NATIVE_DERIVED_DATA/Build/Products/$XCODE_BUILD_CONFIG"

for dylib in "$DYLIB_DIR"/*.dylib(N); do
  if [ -f "$dylib" ]; then
    cp "$dylib" "$FRAMEWORKS_DIR/"
    DYLIB_NAME=$(basename "$dylib")
    install_name_tool -id "@rpath/$DYLIB_NAME" "$FRAMEWORKS_DIR/$DYLIB_NAME"
    codesign_keychain_args=()
    if [[ -n "$SIGNING_KEYCHAIN" ]]; then
      codesign_keychain_args=(--keychain "$SIGNING_KEYCHAIN")
    fi
    codesign --force --sign "$CODE_SIGN_IDENTITY" "${codesign_keychain_args[@]}" "$FRAMEWORKS_DIR/$DYLIB_NAME"
  fi
done

# Update the executable's rpath to find libraries in Frameworks
install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/NewsApp" 2>/dev/null || true

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>$XML_MENU_NAME</string>
  <key>CFBundleDisplayName</key>
  <string>$XML_DISPLAY_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$XML_BUNDLE_IDENTIFIER</string>
  <key>CFBundleExecutable</key>
  <string>NewsApp</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>$XML_BUNDLE_IDENTIFIER</string>
    <key>CFBundleURLSchemes</key><array><string>newsapp</string></array>
  </dict></array>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleSupportedPlatforms</key>
  <array>
    <string>MacOSX</string>
  </array>
  <key>CFBundleShortVersionString</key>
  <string>$XML_APP_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$XML_BUILD_NUMBER</string>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>NewsAppAppGroupIdentifier</key>
  <string>$APP_GROUP_ID</string>
  <key>NewsAppCloudKitContainer</key>
  <string>$CLOUDKIT_CONTAINER</string>
  <key>NSHumanReadableCopyright</key>
  <string>© 2024-2026 Hudley Holdings LLC. All rights reserved.</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSQuitAlwaysKeepsWindows</key>
  <false/>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.news</string>
  <key>CFBundleIconFile</key>
  <string>NewsAppIcon</string>
  <key>CFBundleIconName</key>
  <string>NewsAppIcon</string>
  <key>NSLocationUsageDescription</key>
  <string>$XML_DISPLAY_NAME uses your location only when you choose Use My Location, to show local weather.</string>
  <key>NSLocationWhenInUseUsageDescription</key>
  <string>$XML_DISPLAY_NAME uses your location only when you choose Use My Location, to show local weather.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
  <key>ITSAppUsesNonExemptEncryption</key>
  <false/>
</dict>
</plist>
PLIST

plutil -lint "$CONTENTS_DIR/Info.plist" "$RESOURCES_DIR/PrivacyInfo.xcprivacy" >/dev/null

# Re-sign the app bundle (required after modifying the bundle)
SIGNING_ENTITLEMENTS_FILE="$ROOT_DIR/build/$APP_NAME.entitlements.plist"
expand_entitlements "$ENTITLEMENTS_FILE" "$SIGNING_ENTITLEMENTS_FILE"
if [[ -n "$TEAM_ID" && -n "$PROVISIONING_PROFILE" ]]; then

  /usr/libexec/PlistBuddy -c "Set :com.apple.application-identifier $TEAM_ID.$BUNDLE_IDENTIFIER" "$SIGNING_ENTITLEMENTS_FILE" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM_ID.$BUNDLE_IDENTIFIER" "$SIGNING_ENTITLEMENTS_FILE"
  /usr/libexec/PlistBuddy -c "Set :com.apple.developer.team-identifier $TEAM_ID" "$SIGNING_ENTITLEMENTS_FILE" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$SIGNING_ENTITLEMENTS_FILE"
fi

# Each extension has its own sandbox/group entitlements. Distribution
# profiles, when needed, must match the extension rather than the main app.
for extension_kind in Widgets Share; do
  extension_name="NewsApp${extension_kind}Mac"
  extension_bundle="$CONTENTS_DIR/PlugIns/$extension_name.appex"
  extension_entitlements="$ROOT_DIR/SystemExtensions/$extension_kind/Extension.entitlements"
  extension_profile=""
  if [[ "$extension_kind" == "Widgets" ]]; then
    extension_profile="${WIDGET_PROVISIONING_PROFILE:-}"
  else
    extension_profile="${SHARE_PROVISIONING_PROFILE:-}"
  fi
  if [[ -n "$extension_profile" ]]; then
    [[ -f "$extension_profile" ]] || { echo "Missing extension profile: $extension_profile" >&2; exit 66; }
    cp "$extension_profile" "$extension_bundle/Contents/embedded.provisionprofile"
  fi
done

# Clear inherited extended attributes only after every resource and profile has
# been copied, then fail closed if quarantine remains. This must precede signing
# because changing bundle metadata after signing can invalidate the signature.
/usr/bin/xattr -dr com.apple.quarantine "$APP_DIR"
python3 "$ROOT_DIR/scripts/check_launch_bundle.py" "$APP_DIR"

for extension_kind in Widgets Share; do
  extension_name="NewsApp${extension_kind}Mac"
  extension_bundle="$CONTENTS_DIR/PlugIns/$extension_name.appex"
  extension_entitlements="$ROOT_DIR/build/$extension_name.entitlements.plist"
  expand_entitlements "$ROOT_DIR/SystemExtensions/$extension_kind/Extension.entitlements" "$extension_entitlements"
  extension_signing_args=(--force --sign "$CODE_SIGN_IDENTITY" --entitlements "$extension_entitlements")
  if [[ -n "$SIGNING_KEYCHAIN" ]]; then extension_signing_args+=(--keychain "$SIGNING_KEYCHAIN"); fi
  codesign "${extension_signing_args[@]}" "$extension_bundle"
done

# No --deep: it's deprecated and would stamp the app's entitlements onto any
# nested code (dylibs are already signed individually above), which can fail
# App Store validation.
codesign_args=(--force --sign "$CODE_SIGN_IDENTITY")
if [[ -n "$SIGNING_KEYCHAIN" ]]; then
  codesign_args+=(--keychain "$SIGNING_KEYCHAIN")
fi
if [ -f "$SIGNING_ENTITLEMENTS_FILE" ]; then
  codesign_args+=(--entitlements "$SIGNING_ENTITLEMENTS_FILE")
fi
codesign "${codesign_args[@]}" "$APP_DIR"

echo "Built: $APP_DIR"
