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
app="$staging/Drishi Reader.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
build_id=$(uuidgen)
/usr/libexec/PlistBuddy -c "Add :DrishiReaderBuildID string $build_id" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :SimplePDFBuildID string $build_id" "$app/Contents/Info.plist"
cp "$bin/DrishiReader" "$app/Contents/MacOS/"
ditto "$bin/DrishiReader_DrishiReader.bundle" "$app/Contents/Resources/DrishiReader_DrishiReader.bundle"
swift Scripts/make-icon.swift Artwork/DrishiReader.icon "$app/Contents/Resources/CobaltSpread.icns" \
  "$app/Contents/Resources/DrishiReader_DrishiReader.bundle/Contents/Resources/Resources/CobaltSpread.png"
if xcrun --find actool >/dev/null 2>&1 && xcrun --find ictool >/dev/null 2>&1; then
    xcrun --sdk macosx actool --compile "$app/Contents/Resources" --platform macosx \
      --target-device mac --minimum-deployment-target "$MACOSX_DEPLOYMENT_TARGET" --app-icon DrishiReader \
      --output-partial-info-plist "$staging/icon-info.plist" Artwork/DrishiReader.icon
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIconName string DrishiReader' "$app/Contents/Info.plist"
fi
if [ -n "${GOOGLE_DESKTOP_CONFIG:-}" ]; then
    cp "$GOOGLE_DESKTOP_CONFIG" "$app/Contents/Resources/google-desktop.json"
else
    for previous in "dist/Drishi Reader.app" dist/SimplePDF.app "$HOME/Applications/Drishi Reader.app" "$HOME/Applications/SimplePDF.app"; do
        config="$previous/Contents/Resources/google-desktop.json"
        if [ -f "$config" ]; then
            cp "$config" "$app/Contents/Resources/"
            break
        fi
    done
fi
codesign --force --sign "$signing_identity" "$app"
codesign --verify --deep --strict "$app"
swift Scripts/publish-app.swift "$app" "dist/Drishi Reader.app"

install_dir="$HOME/Applications"
mkdir -p "$install_dir"
install_stage=$(mktemp -d "$install_dir/.drishi-reader.XXXXXX")
trap 'rm -rf "$staging" "$install_stage"' EXIT
ditto "dist/Drishi Reader.app" "$install_stage/Drishi Reader.app"
codesign --verify --deep --strict "$install_stage/Drishi Reader.app"
swift Scripts/publish-app.swift "$install_stage/Drishi Reader.app" "$install_dir/Drishi Reader.app"
