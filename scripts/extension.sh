# Sourced by build.sh after compiling the host.
: "${TEAM_ID:?Set TEAM_ID to your Apple developer team ID}"
: "${APP_PROFILE:?Set APP_PROFILE to the host provisioning profile path}"
: "${CAMERA_PROFILE:?Set CAMERA_PROFILE to the extension provisioning profile path}"
extension_id=com.andresmarpz.Luma.Camera
extension="$contents/Library/SystemExtensions/$extension_id.systemextension"
mkdir -p "$extension/Contents/MacOS"
swiftc -swift-version 5 -target arm64-apple-macos15.0 -O extension/Sources/*.swift -o "$extension/Contents/MacOS/LumaCamera"
sed 's/$(TeamIdentifierPrefix)/'"$TEAM_ID"'./g' extension/Info.plist > "$extension/Contents/Info.plist"
plutil -replace CFBundleExecutable -string LumaCamera "$extension/Contents/Info.plist"
cp "$CAMERA_PROFILE" "$extension/Contents/embedded.provisionprofile"
cp "$APP_PROFILE" "$contents/embedded.provisionprofile"
cat >.build/host.entitlements <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>com.apple.developer.system-extension.install</key><true/>
<key>com.apple.security.device.camera</key><true/>
<key>com.apple.application-identifier</key><string>$TEAM_ID.com.andresmarpz.Luma</string>
<key>com.apple.developer.team-identifier</key><string>$TEAM_ID</string>
<key>com.apple.security.application-groups</key><array><string>$TEAM_ID.com.andresmarpz.Luma</string></array>
</dict></plist>
EOF
sed 's/$(TeamIdentifierPrefix)/'"$TEAM_ID"'./g' extension/LumaCameraExtension.entitlements > .build/extension.entitlements
plutil -insert com.apple.application-identifier -string "$TEAM_ID.$extension_id" .build/extension.entitlements
plutil -insert com.apple.developer.team-identifier -string "$TEAM_ID" .build/extension.entitlements
codesign -f -s "$identity" --options runtime --entitlements .build/extension.entitlements "$extension"
flags=(--options runtime --entitlements .build/host.entitlements)