#!/usr/bin/env bash
# Builds gryonixmailcore for the Apple platforms and packs it as an
# XCFramework the Xcode project links against, plus the generated Swift.
#
#   Tools/build-core.sh            — macOS only (works with Homebrew rust)
#   Tools/build-core.sh --ios      — adds device and simulator (needs rustup)
#
# Output: Apple/Generated/GryonixMailCore.swift and
#         Apple/Frameworks/GryonixMailCoreFFI.xcframework
#
# The iOS device slice builds here, but only the simulator one runs without an
# Apple developer team — a device install needs a real signing identity.
set -euo pipefail

# xcodebuild refuses to run under the Command Line Tools directory. Pointing at
# Xcode this way needs no sudo, so the build works on a fresh machine.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

cd "$(dirname "$0")/.."
ROOT="$PWD"
CORE="$ROOT/Core"
OUT_SWIFT="$ROOT/Apple/Generated"
OUT_FW="$ROOT/Apple/Frameworks"
PROFILE="${PROFILE:-release}"
LIB=libgryonixmailcore.a

WANT_IOS=0
[[ "${1:-}" == "--ios" ]] && WANT_IOS=1

# Homebrew's rust ships no iOS std, and Homebrew's rustup is keg-only so it
# does not shadow it. Both can therefore be installed at once, and this is
# where we pick: whichever cargo can actually build the targets we asked for.
RUSTUP_BIN="$(brew --prefix rustup 2>/dev/null || true)/bin"
[[ -d "$RUSTUP_BIN" ]] && PATH="$RUSTUP_BIN:$PATH"

targets=(aarch64-apple-darwin)
CARGO=cargo
if [[ $WANT_IOS == 1 ]]; then
    if ! command -v rustup >/dev/null; then
        echo "--ios needs rustup for the iOS std libraries:" >&2
        echo "  brew install rustup" >&2
        echo "  export PATH=\"\$(brew --prefix rustup)/bin:\$PATH\"" >&2
        echo "  rustup toolchain install stable --profile minimal" >&2
        echo "  rustup target add aarch64-apple-ios aarch64-apple-ios-sim" >&2
        exit 1
    fi
    missing=()
    for t in aarch64-apple-ios aarch64-apple-ios-sim; do
        rustup target list --installed | grep -qx "$t" || missing+=("$t")
    done
    if (( ${#missing[@]} )); then
        echo "rustup target add ${missing[*]}" >&2
        exit 1
    fi
    # rustup's cargo, not Homebrew's: only the former knows these targets.
    CARGO="$(rustup which cargo)"
    targets+=(aarch64-apple-ios aarch64-apple-ios-sim)
fi

cd "$CORE"
# Match the app's deployment targets, or the linker warns on every object file
# that the core was built for a newer macOS than the app supports.
export MACOSX_DEPLOYMENT_TARGET=26.0
export IPHONEOS_DEPLOYMENT_TARGET=26.0
for t in "${targets[@]}"; do
    echo "==> cargo build --target $t"
    "$CARGO" build --profile "$PROFILE" --target "$t" -p gryonixmailcore
done

echo "==> uniffi bindings"
mkdir -p "$OUT_SWIFT"
# Generated from the built library itself, so the Swift can never describe an
# API the binary does not have.
"$CARGO" run --quiet --bin uniffi-bindgen -- generate \
    --library "$CORE/target/aarch64-apple-darwin/$PROFILE/libgryonixmailcore.dylib" \
    --language swift \
    --no-format \
    --out-dir "$OUT_SWIFT"

# uniffi emits a modulemap per library; Xcode wants one header directory per
# XCFramework slice, so the headers move next to the static library.
HEADERS="$CORE/target/uniffi-headers"
rm -rf "$HEADERS" && mkdir -p "$HEADERS"
mv "$OUT_SWIFT"/*.h "$HEADERS/"
cat "$OUT_SWIFT"/*.modulemap > "$HEADERS/module.modulemap"
rm -f "$OUT_SWIFT"/*.modulemap
mv "$OUT_SWIFT/gryonixmailcore.swift" "$OUT_SWIFT/GryonixMailCore.swift"

echo "==> xcframework"
rm -rf "$OUT_FW/GryonixMailCoreFFI.xcframework"
mkdir -p "$OUT_FW"
args=()
for t in "${targets[@]}"; do
    args+=(-library "$CORE/target/$t/$PROFILE/$LIB" -headers "$HEADERS")
done
xcodebuild -create-xcframework "${args[@]}" \
    -output "$OUT_FW/GryonixMailCoreFFI.xcframework" >/dev/null

echo "done: $OUT_FW/GryonixMailCoreFFI.xcframework"
