#!/usr/bin/env bash
set -euo pipefail

cd "$(cd "$(dirname "$0")" && pwd)"

# ── Directory layout ─────────────────────────────────────────────────────────
XCODE_DIR="GboardIME"
BUILD_DIR="$XCODE_DIR/build/release"
APP_NAME="GboardIME.app"
USER_INSTALL_DIR="$HOME/Library/Input Methods"
# Only input methods under /Library/Input Methods join the system's secure
# keyboard input source list, so Gboard stays usable while Secure Keyboard
# Entry or another secure input session is active.
SYSTEM_INSTALL_DIR="/Library/Input Methods"
ENTITLEMENTS="$XCODE_DIR/GboardIME.entitlements"

usage() {
    echo "Usage: $0 [build|install [--system]|uninstall|clean]"
    echo "  build     Build the app (default)"
    echo "  install   Build, install to ~/Library/Input Methods, and sign"
    echo "            --system: install to /Library/Input Methods (sudo) to"
    echo "            support Secure Keyboard Entry"
    echo "  uninstall Remove from both install locations"
    echo "  clean     Remove build artifacts"
}

copy_engine_resources() {
    scripts/copy_engine_resources.sh "$1"
    echo "Copied native engine and pinyin data pack"
}

has_xcodebuild() {
    xcodebuild -version >/dev/null 2>&1
}

build_with_xcodebuild() {
    echo "Building GboardIME (Release) with xcodebuild..."
    (
        cd "$XCODE_DIR"
        xcodebuild -quiet \
            -scheme GboardIME \
            -configuration Release \
            build \
            CONFIGURATION_BUILD_DIR="build/release"
    )
}

# Fallback for machines with only the Command Line Tools installed. Mirrors the
# Xcode project's Release settings; update both when adding sources or flags.
build_with_swiftc() {
    echo "Building GboardIME (Release) with swiftc (Xcode not found)..."
    local target="arm64-apple-macos13.0"
    local app="$BUILD_DIR/$APP_NAME"
    local obj_dir="$BUILD_DIR/obj"
    local c_srcs=("$XCODE_DIR"/ime/*.c "$XCODE_DIR"/engine/*.c)
    local objs=()

    rm -rf "$app" "$obj_dir"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$obj_dir"
    python3 scripts/gen_chaizi_tables.py "$obj_dir"

    for src in "${c_srcs[@]}"; do
        local obj="$obj_dir/$(basename "${src%.c}").o"
        clang -c -Os -target "$target" \
            -I"$XCODE_DIR/engine" -I"$XCODE_DIR/ime" -I"$obj_dir" \
            -o "$obj" "$src"
        objs+=("$obj")
    done

    swiftc -O -swift-version 5 -target "$target" \
        -I"$XCODE_DIR/engine" -I"$XCODE_DIR/ime" \
        -import-objc-header "$XCODE_DIR/ime/GboardBridge.h" \
        -framework Cocoa -framework InputMethodKit \
        -o "$app/Contents/MacOS/GboardIME" \
        "$XCODE_DIR"/ime/*.swift "${objs[@]}"

    cp "$XCODE_DIR/Info.plist" "$app/Contents/Info.plist"
    printf 'APPL????' > "$app/Contents/PkgInfo"
    rm -rf "$obj_dir"
}

do_build() {
    # The Xcode project copies engine resources in its own build phase.
    if has_xcodebuild; then
        build_with_xcodebuild
    else
        build_with_swiftc
        copy_engine_resources "$BUILD_DIR/$APP_NAME"
    fi
    echo "Built: $BUILD_DIR/$APP_NAME"
}

do_install() {
    local install_dir="$USER_INSTALL_DIR" other_dir="$SYSTEM_INSTALL_DIR"
    local sudo="" other_sudo="sudo"
    case "${1:-}" in
        "") ;;
        --system)
            install_dir="$SYSTEM_INSTALL_DIR" other_dir="$USER_INSTALL_DIR"
            sudo="sudo" other_sudo=""
            ;;
        *) echo "Unknown install option: $1"; usage; exit 1 ;;
    esac

    # Ask for the password before touching the existing install.
    if [ -n "$sudo" ] || { [ -n "$other_sudo" ] && [ -e "$other_dir/$APP_NAME" ]; }; then
        sudo -v
    fi

    do_build

    codesign --force --deep --sign - \
        --entitlements "$ENTITLEMENTS" \
        "$BUILD_DIR/$APP_NAME"

    echo "Installing to $install_dir..."
    killall GboardIME 2>/dev/null || true
    sleep 2

    $sudo mkdir -p "$install_dir"
    $sudo rm -rf "$install_dir/$APP_NAME"
    $sudo cp -R "$BUILD_DIR/$APP_NAME" "$install_dir/$APP_NAME"

    # Remove the copy in the other location so only one bundle registers
    # this ID.
    if [ -e "$other_dir/$APP_NAME" ]; then
        $other_sudo rm -rf "$other_dir/$APP_NAME"
    fi

    # The system may relaunch the old binary while the copy is in progress.
    killall GboardIME 2>/dev/null || true

    echo "Installed and signed."
    echo ""
    echo "To activate:"
    echo "  1. Log out and log back in (or restart)"
    echo "  2. System Settings → Keyboard → Input Sources → Edit → + → Chinese, Simplified → GboardIME"
    echo "  3. Switch to GboardIME from the menu bar input source picker"
}

do_uninstall() {
    killall GboardIME 2>/dev/null || true
    rm -rf "$USER_INSTALL_DIR/$APP_NAME"
    if [ -e "$SYSTEM_INSTALL_DIR/$APP_NAME" ]; then
        sudo rm -rf "$SYSTEM_INSTALL_DIR/$APP_NAME"
    fi
    echo "Uninstalled."
}

do_clean() {
    rm -rf "$XCODE_DIR/build"
    rm -f tests/test_engine
    rm -rf tests/test_engine.dSYM
    echo "Cleaned."
}

if [ $# -gt 2 ] || { [ $# -eq 2 ] && [ "$1" != install ]; }; then
    echo "Unexpected arguments: $*"; usage; exit 1
fi

case "${1:-build}" in
    build)     do_build ;;
    install)   do_install "${2:-}" ;;
    uninstall) do_uninstall ;;
    clean)     do_clean ;;
    -h|--help) usage ;;
    *)         echo "Unknown command: $1"; usage; exit 1 ;;
esac
