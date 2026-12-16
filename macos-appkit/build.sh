#!/usr/bin/env bash
# Builds build/Anivox.app and build/Anivox_<version>.dmg. Needs the Xcode command line tools and Rust.
# ARCHS="arm64 x86_64" makes a universal app (default: this Mac's architecture).
set -euo pipefail
cd "$(dirname "$0")"

export MACOSX_DEPLOYMENT_TARGET=12.3
archs="${ARCHS:-$(uname -m)}"
version="$(sed -n 's/^version = "\(.*\)"$/\1/p' native/Cargo.toml | head -n 1)"
app=build/Anivox.app

rm -rf build
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/dmg

binaries=()
for arch in $archs; do
    case "$arch" in
        arm64) rust_target=aarch64-apple-darwin ;;
        x86_64) rust_target=x86_64-apple-darwin ;;
        *) echo "Unknown architecture: $arch" >&2; exit 1 ;;
    esac
    cargo build --release --locked --manifest-path native/Cargo.toml \
        --target-dir native/target --target "$rust_target"
    xcrun swiftc -swift-version 5 -O -parse-as-library -module-name Anivox \
        -target "$arch-apple-macos$MACOSX_DEPLOYMENT_TARGET" \
        -import-objc-header native/anivox.h \
        Sources/*.swift -L "native/target/$rust_target/release" -lanivox_appkit_ffi -liconv \
        -framework CoreFoundation -framework Security -framework SystemConfiguration \
        -o "build/Anivox-$arch"
    binaries+=("build/Anivox-$arch")
done
lipo -create "${binaries[@]}" -output "$app/Contents/MacOS/Anivox"
strip -x "$app/Contents/MacOS/Anivox"

cp Info.plist "$app/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion; do
    /usr/libexec/PlistBuddy -c "Set :$key $version" "$app/Contents/Info.plist"
done
cp ../src-tauri/icons/icon.icns scripts/ipc-shim.js ../src-tauri/scripts/inject-macos.js \
    "$app/Contents/Resources/"

# Ad-hoc signature: enough to run on Apple Silicon, not a Developer ID and not notarized.
codesign --force --sign - "$app"
codesign --verify --strict "$app"

cp -R "$app" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -quiet -volname Anivox -srcfolder build/dmg -format UDZO "build/Anivox_$version.dmg"
rm -rf build/dmg "${binaries[@]}"
echo "Done: macos-appkit/$app, macos-appkit/build/Anivox_$version.dmg"
