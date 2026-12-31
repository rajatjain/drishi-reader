#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --locked --release --manifest-path Core/Cargo.toml
developer=$(xcode-select -p)
plugin="$developer/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [ -f "$plugin" ]; then
    set -- "$@" -Xswiftc -load-plugin-library -Xswiftc "$plugin"
fi
swift test --package-path ../drishi-ai "$@"
exec swift test "$@"
