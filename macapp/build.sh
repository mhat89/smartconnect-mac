#!/bin/bash
# Build SmartConnect.app for macOS as separate Apple Silicon and Intel builds.
#
#   ./macapp/build.sh                     # build both architectures into build/<arch>/
#   ./macapp/build.sh --arch arm64        # Apple Silicon only
#   ./macapp/build.sh --arch x86_64       # Intel only
#   ./macapp/build.sh --arch all --dmg    # both + dist/SmartConnect-<version>-<arch>.dmg
#   ./macapp/build.sh --run               # build the native architecture and launch it
#   ./macapp/build.sh --install           # build the native architecture, install and launch it
#
# Requirements: Xcode Command Line Tools (swiftc) and a Rust toolchain with the
# aarch64-apple-darwin and/or x86_64-apple-darwin standard libraries (missing targets are added
# with rustup when it is available). The webcam helper is built too when GStreamer is installed
# (`brew install gstreamer libnice-gstreamer`); without it the app is built without the webcam.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="SmartConnect"
BUNDLE_ID="app.smartconnect.mac"
VERSION="2.2.1"
BUILD_DIR="$ROOT/build"
DIST_DIR="$ROOT/dist"
APPEX_NAME="SmartConnectShare"

RUN=0
INSTALL=0
DMG=0
ARCH=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --arch)
            [ "$#" -ge 2 ] || { echo "--arch needs arm64, x86_64 or all" >&2; exit 2; }
            case "$2" in
                arm64|apple-silicon|aarch64) ARCH=arm64 ;;
                x86_64|intel|x64) ARCH=x86_64 ;;
                all|both) ARCH=all ;;
                native|host) ARCH=host ;;
                *) echo "unknown architecture: $2 (use arm64, x86_64 or all)" >&2; exit 2 ;;
            esac
            shift 2
            ;;
        --arch=*)
            value="${1#--arch=}"
            case "$value" in
                arm64|apple-silicon|aarch64) ARCH=arm64 ;;
                x86_64|intel|x64) ARCH=x86_64 ;;
                all|both) ARCH=all ;;
                native|host) ARCH=host ;;
                *) echo "unknown architecture: $value (use arm64, x86_64 or all)" >&2; exit 2 ;;
            esac
            shift
            ;;
        --dmg) DMG=1; shift ;;
        --run) RUN=1; shift ;;
        --install) INSTALL=1; RUN=1; shift ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if ! command -v cargo >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    [ -f "$HOME/.cargo/env" ] && source "$HOME/.cargo/env"
fi
command -v cargo >/dev/null || { echo "cargo not found (install Rust from https://rustup.rs)" >&2; exit 1; }
command -v swiftc >/dev/null || { echo "swiftc not found (install Xcode Command Line Tools)" >&2; exit 1; }

HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
    arm64|x86_64) ;;
    *) echo "unsupported host architecture: $HOST_ARCH" >&2; exit 1 ;;
esac

if [ -z "$ARCH" ]; then
    if [ "$RUN" = 1 ] || [ "$INSTALL" = 1 ]; then
        ARCH="$HOST_ARCH"
    else
        ARCH=all
    fi
fi
if [ "$ARCH" = "host" ]; then
    ARCH="$HOST_ARCH"
fi

if [ "$ARCH" = "all" ]; then
    if [ "$RUN" = 1 ] || [ "$INSTALL" = 1 ]; then
        echo "--run and --install need one architecture; pass --arch arm64 or --arch x86_64" >&2
        exit 2
    fi
    ARCHS=(arm64 x86_64)
else
    ARCHS=("$ARCH")
    if [ "$INSTALL" = 1 ] && [ "$ARCH" != "$HOST_ARCH" ]; then
        echo "--install only supports this Mac's architecture ($HOST_ARCH); use --run to test another build" >&2
        exit 2
    fi
fi

rust_target_for() {
    case "$1" in
        arm64) echo "aarch64-apple-darwin" ;;
        x86_64) echo "x86_64-apple-darwin" ;;
    esac
}

swift_target_for() {
    case "$1" in
        arm64) echo "arm64-apple-macosx13.0" ;;
        x86_64) echo "x86_64-apple-macosx13.0" ;;
    esac
}

# Building one architecture needs that architecture's standard library.
if command -v rustup >/dev/null 2>&1; then
    for arch in "${ARCHS[@]}"; do
        triple="$(rust_target_for "$arch")"
        if ! rustup target list --installed | grep -qx "$triple"; then
            echo "==> installing Rust target $triple"
            rustup target add "$triple"
        fi
    done
fi

mkdir -p "$BUILD_DIR"

# The extra `-Xlinker -w` on cross-builds silences a harmless ld warning when the Command Line
# Tools' optional libswiftCompatibilityPacks.a lacks the foreign architecture slice; compiler
# diagnostics and linker errors are still shown.
build_swift() {
    local arch="$1"
    local output="$2"
    shift 2
    local target
    target="$(swift_target_for "$arch")"
    if [ "$arch" != "$HOST_ARCH" ]; then
        swiftc "$@" -target "$target" -Xlinker -w -o "$output"
    else
        swiftc "$@" -target "$target" -o "$output"
    fi
}

WEBCAM=0
GST_FW_DIR="/Library/Frameworks/GStreamer.framework/Versions/Current"
GST_FW_PKGCONFIG="$GST_FW_DIR/lib/pkgconfig"
GST_FW_RPATH=""
if [ -d "$GST_FW_PKGCONFIG" ]; then
    export PKG_CONFIG_PATH="$GST_FW_PKGCONFIG${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    GST_FW_RPATH="$GST_FW_DIR/lib"
fi
if command -v pkg-config >/dev/null && pkg-config --exists gstreamer-webrtc-1.0 gstreamer-sdp-1.0; then
    WEBCAM=1
fi

build_arch() {
    local arch="$1"
    local triple app_dir app appex webcam_bin speaker_bin display_bin brew_prefix
    triple="$(rust_target_for "$arch")"
    app_dir="$BUILD_DIR/$arch"
    app="$app_dir/$APP_NAME.app"
    appex="$app/Contents/PlugIns/$APPEX_NAME.appex"

    echo "==> building smartconnectd for $arch ($triple)"
    cargo build --release --target "$triple" -p smartconnect-mac

    echo "==> building smartconnect-files for $arch ($triple)"
    cargo build --release --target "$triple" -p smartconnect-files

    webcam_bin=0
    if [ "$WEBCAM" = 1 ]; then
        echo "==> building smartconnect-webcam for $arch ($triple)"
        if [ -n "$GST_FW_RPATH" ]; then
            if RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C link-arg=-Wl,-rpath,$GST_FW_RPATH" \
                cargo build --release --target "$triple" -p smartconnect-webcam; then
                webcam_bin=1
            else
                echo "warning: smartconnect-webcam skipped for $arch (GStreamer libraries for that architecture not available?)" >&2
            fi
        elif cargo build --release --target "$triple" -p smartconnect-webcam; then
            webcam_bin=1
        else
            echo "warning: smartconnect-webcam skipped for $arch (GStreamer libraries for that architecture not available?)" >&2
        fi
    elif [ -d "$GST_FW_DIR" ] && [ ! -d "$GST_FW_PKGCONFIG" ]; then
        echo "==> skipping smartconnect-webcam for $arch: GStreamer runtime is installed, but the devel package (headers/pkgconfig) is missing (install gstreamer-1.0-devel-*.pkg)"
    else
        echo "==> skipping smartconnect-webcam for $arch: GStreamer not found (install gstreamer-1.0-devel-*.pkg or brew install gstreamer libnice-gstreamer)"
    fi

    # Phone-as-display sender (svc 202): same GStreamer gate as the webcam helper.
    display_bin=0
    if [ "$WEBCAM" = 1 ]; then
        echo "==> building smartconnect-display for $arch ($triple)"
        if [ -n "$GST_FW_RPATH" ]; then
            if RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C link-arg=-Wl,-rpath,$GST_FW_RPATH" \
                cargo build --release --target "$triple" -p smartconnect-display; then
                display_bin=1
            else
                echo "warning: smartconnect-display skipped for $arch (GStreamer libraries for that architecture not available?)" >&2
            fi
        elif cargo build --release --target "$triple" -p smartconnect-display; then
            display_bin=1
        else
            echo "warning: smartconnect-display skipped for $arch (GStreamer libraries for that architecture not available?)" >&2
        fi
    fi

    # Phone-audio A2DP sink (vendored mini-speakers, MIT): built only when this arch's
    # Homebrew ffmpeg libraries are present, like the webcam helper above. The binary
    # links libavcodec/libavutil/libswresample dynamically, so the receiving Mac needs
    # ffmpeg installed at runtime too (brew install ffmpeg); the app says so when the
    # sink exits immediately. Cross-arch builds skip when that arch's prefix is absent.
    speaker_bin=0
    if [ "$arch" = "arm64" ]; then brew_prefix="/opt/homebrew"; else brew_prefix="/usr/local"; fi
    if [ -e "$brew_prefix/lib/libavcodec.dylib" ] && [ -f "$ROOT/vendor/mini-speakers/bt_a2dp_sink.m" ]; then
        echo "==> building bt_a2dp_sink (mini-speakers) for $arch"
        mkdir -p "$app_dir"
        if clang -arch "$arch" -O2 -fobjc-arc \
            -I"$brew_prefix/include" -I"$ROOT/vendor/mini-speakers" \
            -o "$app_dir/bt_a2dp_sink" "$ROOT/vendor/mini-speakers/bt_a2dp_sink.m" \
            -framework Foundation -framework IOBluetooth -framework CoreBluetooth \
            -framework AudioToolbox -framework CoreAudio -framework IOKit \
            -L"$brew_prefix/lib" -Wl,-rpath,"$brew_prefix/lib" \
            -lavcodec -lavutil -lswresample -lpthread; then
            speaker_bin=1
        else
            echo "warning: bt_a2dp_sink skipped for $arch (ffmpeg libraries for that architecture not available?)" >&2
        fi
    else
        echo "==> skipping bt_a2dp_sink for $arch: ffmpeg not found under $brew_prefix (brew install ffmpeg)"
    fi

    mkdir -p "$app_dir"
    echo "==> building Swift helper for $arch"
    build_swift "$arch" "$app_dir/smartconnect-mac-helper" \
        -O -swift-version 5 \
        -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist \
        -Xlinker "$ROOT/macapp/HelperInfo.plist" \
        macapp/SmartConnectHelper.swift

    echo "==> building menu-bar app for $arch"
    build_swift "$arch" "$app_dir/$APP_NAME" \
        -parse-as-library -O -swift-version 5 \
        macapp/SmartConnectApp.swift

    echo "==> building Finder Share extension for $arch"
    build_swift "$arch" "$app_dir/$APPEX_NAME" \
        -parse-as-library -application-extension -O -swift-version 5 \
        -framework AppKit -framework Foundation -framework UniformTypeIdentifiers \
        -Xlinker -e -Xlinker _NSExtensionMain \
        macapp/SmartConnectShare.swift

    echo "==> assembling $app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" \
        "$appex/Contents/MacOS" "$appex/Contents/Resources"
    cp "$app_dir/$APP_NAME" "$app/Contents/MacOS/$APP_NAME"
    cp "target/$triple/release/smartconnectd" "$app/Contents/MacOS/smartconnectd"
    cp "target/$triple/release/smartconnect-files" "$app/Contents/MacOS/smartconnect-files"
    if [ "$webcam_bin" = 1 ]; then
        cp "target/$triple/release/smartconnect-webcam" "$app/Contents/MacOS/smartconnect-webcam"
    fi
    if [ "$display_bin" = 1 ]; then
        cp "target/$triple/release/smartconnect-display" "$app/Contents/MacOS/smartconnect-display"
    fi
    if [ "$speaker_bin" = 1 ]; then
        cp "$app_dir/bt_a2dp_sink" "$app/Contents/MacOS/bt_a2dp_sink"
    fi
    cp "$app_dir/smartconnect-mac-helper" "$app/Contents/MacOS/smartconnect-mac-helper"
    chmod +x "$app/Contents/MacOS/"*
    cp macapp/Info.plist "$app/Contents/Info.plist"
    cp macapp/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
    cp macapp/MenuBarIcon.png macapp/MenuBarIcon@2x.png "$app/Contents/Resources/"
    # mini-speakers one-time enable/disable scripts (Phone Audio), with its MIT license.
    mkdir -p "$app/Contents/Resources/mini-speakers"
    cp vendor/mini-speakers/enable-bt-sink.sh vendor/mini-speakers/disable-bt-sink.sh \
       vendor/mini-speakers/LICENSE "$app/Contents/Resources/mini-speakers/"
    printf 'APPL????' > "$app/Contents/PkgInfo"

    cp "$app_dir/$APPEX_NAME" "$appex/Contents/MacOS/$APPEX_NAME"
    chmod +x "$appex/Contents/MacOS/$APPEX_NAME"
    cp macapp/ShareExtensionInfo.plist "$appex/Contents/Info.plist"
    cp macapp/AppIcon.icns "$appex/Contents/Resources/AppIcon.icns"

    # Ad-hoc signing keeps macOS TCC and Gatekeeper happy for a local build. Sign nested executables
    # and app extensions first so the outer bundle's signature covers them.
    echo "==> signing $arch (ad-hoc)"
    codesign --force --sign - --identifier "$BUNDLE_ID.helper" "$app/Contents/MacOS/smartconnect-mac-helper"
    codesign --force --sign - --identifier "$BUNDLE_ID.daemon" "$app/Contents/MacOS/smartconnectd"
    codesign --force --sign - --identifier "$BUNDLE_ID.files" "$app/Contents/MacOS/smartconnect-files"
    if [ "$webcam_bin" = 1 ]; then
        codesign --force --sign - --identifier "$BUNDLE_ID.webcam" "$app/Contents/MacOS/smartconnect-webcam"
    fi
    if [ "$display_bin" = 1 ]; then
        codesign --force --sign - --identifier "$BUNDLE_ID.display" "$app/Contents/MacOS/smartconnect-display"
    fi
    if [ "$speaker_bin" = 1 ]; then
        codesign --force --sign - --identifier "$BUNDLE_ID.speaker" "$app/Contents/MacOS/bt_a2dp_sink"
    fi
    codesign --force --sign - --identifier "$BUNDLE_ID.share" \
        --entitlements "$ROOT/macapp/ShareExtension.entitlements" \
        "$appex"
    # Pin the designated requirement to the bundle ID only: with plain ad-hoc signing the
    # DR embeds the cdhash, so every rebuild changed the app's code identity and macOS
    # TCC (Accessibility for Cross Control) dropped the grant, forcing a manual
    # remove/re-add in Settings after each build. An identifier-only DR survives
    # rebuilds (any ad-hoc binary claiming this bundle ID also matches — acceptable for
    # a locally built app). Apply it on the bundle seal, which signs the main binary.
    codesign --force --sign - --identifier "$BUNDLE_ID" \
        --requirements "=designated => identifier \"$BUNDLE_ID\"" "$app"
    codesign --verify --deep --strict "$app"

    # Refresh Launch Services so the icon, bundle id, and Share extension are picked up after rebuilding.
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -f "$app" >/dev/null 2>&1 || true

    echo "built $app"
}

for arch in "${ARCHS[@]}"; do
    build_arch "$arch"
done

if [ "$DMG" = 1 ]; then
    mkdir -p "$DIST_DIR"
    for arch in "${ARCHS[@]}"; do
        app="$BUILD_DIR/$arch/$APP_NAME.app"
        stage="$BUILD_DIR/dmg-$arch"
        dmg="$DIST_DIR/SmartConnect-$VERSION-$arch.dmg"
        echo "==> packaging $dmg"
        rm -rf "$stage"
        mkdir -p "$stage"
        ditto "$app" "$stage/$APP_NAME.app"
        ln -s /Applications "$stage/Applications"
        rm -f "$dmg"
        hdiutil create -volname "$APP_NAME" -srcfolder "$stage" -ov -format UDZO "$dmg" >/dev/null
        rm -rf "$stage"
        echo "packaged $dmg"
        shasum -a 256 "$dmg"
    done
fi

if [ "$INSTALL" = 1 ]; then
    app="$BUILD_DIR/$ARCH/$APP_NAME.app"
    echo "==> installing $app to /Applications"
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$app" "/Applications/$APP_NAME.app"
    xattr -dr com.apple.quarantine "/Applications/$APP_NAME.app" 2>/dev/null || true
    app="/Applications/$APP_NAME.app"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -f "$app" >/dev/null 2>&1 || true
    pluginkit -a "$app/Contents/PlugIns/$APPEX_NAME.appex" >/dev/null 2>&1 || true
fi

if [ "$RUN" = 1 ]; then
    app="$BUILD_DIR/$ARCH/$APP_NAME.app"
    [ "$INSTALL" = 1 ] && app="/Applications/$APP_NAME.app"
    echo "==> launching $app"
    open "$app"
fi
