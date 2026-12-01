#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
signing_identity="-"
if [ -f .signing-identity ]; then
    signing_identity=$(cat .signing-identity)
    if [ -z "$signing_identity" ] || [ "$signing_identity" = "-" ]; then
        echo "Set .signing-identity to the name or fingerprint of your code-signing certificate." >&2
        exit 1
    fi
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --locked --release --manifest-path Core/Cargo.toml
swift build -c release
bin=$(swift build -c release --show-bin-path)
mkdir -p dist
staging=$(mktemp -d dist/.stage.XXXXXX)
trap 'rm -rf "$staging"' EXIT
app="$staging/SimplePDF.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :SimplePDFBuildID string $(uuidgen)" "$app/Contents/Info.plist"
cp "$bin/SimplePDF" "$app/Contents/MacOS/"
ditto "$bin/SimplePDF_SimplePDF.bundle" "$app/Contents/Resources/SimplePDF_SimplePDF.bundle"
swift Scripts/make-icon.swift Artwork/SimplePDF.icon "$app/Contents/Resources/CobaltSpread.icns" \
  "$app/Contents/Resources/SimplePDF_SimplePDF.bundle/Contents/Resources/Resources/CobaltSpread.png"
if xcrun --find actool >/dev/null 2>&1 && xcrun --find ictool >/dev/null 2>&1; then
    xcrun --sdk macosx actool --compile "$app/Contents/Resources" --platform macosx \
      --target-device mac --minimum-deployment-target "$MACOSX_DEPLOYMENT_TARGET" --app-icon SimplePDF \
      --output-partial-info-plist "$staging/icon-info.plist" Artwork/SimplePDF.icon
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIconName string SimplePDF' "$app/Contents/Info.plist"
fi
if [ -n "${GOOGLE_DESKTOP_CONFIG:-}" ]; then
    cp "$GOOGLE_DESKTOP_CONFIG" "$app/Contents/Resources/google-desktop.json"
elif [ -f dist/SimplePDF.app/Contents/Resources/google-desktop.json ]; then
    cp dist/SimplePDF.app/Contents/Resources/google-desktop.json "$app/Contents/Resources/"
fi
codesign --force --sign "$signing_identity" "$app"
codesign --verify --deep --strict "$app"
swift Scripts/publish-app.swift "$app" dist/SimplePDF.app

install_dir="$HOME/Applications"
mkdir -p "$install_dir"
install_stage=$(mktemp -d "$install_dir/.simplepdf.XXXXXX")
trap 'rm -rf "$staging" "$install_stage"' EXIT
ditto dist/SimplePDF.app "$install_stage/SimplePDF.app"
codesign --verify --deep --strict "$install_stage/SimplePDF.app"
swift Scripts/publish-app.swift "$install_stage/SimplePDF.app" "$install_dir/SimplePDF.app"
