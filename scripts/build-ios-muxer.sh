#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$ROOT_DIR/apps/ios/Frameworks"
HEADERS_DIR="$OUT_DIR/headers"
XCFRAMEWORK="$OUT_DIR/WrecMuxer.xcframework"

echo "==> Building crates/muxer for aarch64-apple-ios (device) and aarch64-apple-ios-sim (simulator)"
cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p muxer --release --target aarch64-apple-ios
cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p muxer --release --target aarch64-apple-ios-sim

rm -rf "$HEADERS_DIR" "$XCFRAMEWORK"
mkdir -p "$HEADERS_DIR"
cp "$ROOT_DIR/crates/muxer/include/wrec_muxer.h" "$HEADERS_DIR/wrec_muxer.h"

cat > "$HEADERS_DIR/module.modulemap" <<'EOF'
module WrecMuxer {
    header "wrec_muxer.h"
    export *
}
EOF

echo "==> Packaging $XCFRAMEWORK"
xcodebuild -create-xcframework \
    -library "$ROOT_DIR/target/aarch64-apple-ios/release/libwrec_muxer.a" \
    -headers "$HEADERS_DIR" \
    -library "$ROOT_DIR/target/aarch64-apple-ios-sim/release/libwrec_muxer.a" \
    -headers "$HEADERS_DIR" \
    -output "$XCFRAMEWORK"

rm -rf "$HEADERS_DIR"
echo "==> Done: $XCFRAMEWORK"
