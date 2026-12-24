#!/bin/zsh
# Launch a copy of the app that can't touch the real library: its own bundle ID
# and container, no app group, UI stage commands on. Build it first with:
#   BUNDLE_IDENTIFIER=com.example.newsapp.runcheck13 APP_NAME=NewsAppRunCheck \
#   MENU_NAME="News RunCheck" DISPLAY_NAME="News RunCheck" CODE_SIGN_IDENTITY=- \
#   scripts/make_app_bundle.sh debug
set -eu
here=${0:A:h}; app=${1:-$here/../../build/NewsAppRunCheck.app}; app=${app:A}
id=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" $app/Contents/Info.plist)
[[ $id == com.example.newsapp.runcheck13 ]] || { echo "Refusing: $id is not the test copy"; exit 1; }
rm -rf $app/Contents/PlugIns   # the widget and share extension use the shared app group
codesign --force --sign - --entitlements $here/runcheck.entitlements $app
ents=$(codesign -d --entitlements - $app 2>/dev/null)
[[ $ents == *app-sandbox* && $ents != *application-groups* ]] || { echo "Not isolated, not launching"; exit 1; }
open -n -g --env SCREENSHOT_STAGE=1 $app
for i in {1..20}; do T=1 $here/stage windowSize:1400x900 2>/dev/null && exit 0; done
echo "Launched, but it doesn't answer stage commands"; exit 1
