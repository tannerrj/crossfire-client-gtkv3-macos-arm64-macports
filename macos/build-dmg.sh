#!/bin/bash
# Build a self-contained Crossfire.app bundle and package it as a .dmg.
#
# This script is macOS-only and is not invoked by the cross-platform CMake
# build. It assumes dependencies have been installed via MacPorts (gtk3,
# vala, libpng, SDL2_mixer, dylibbundler, create-dmg) and that the project
# has already been configured/built in ./build, e.g.:
#
#   mkdir -p build && cd build
#   cmake .. -G Ninja -DCMAKE_BUILD_TYPE=Release
#   cmake --build .
#
# Usage: macos/build-dmg.sh [path-to-build-dir]

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${1:-$ROOT_DIR/build}"
MACPORTS_PREFIX="${MACPORTS_PREFIX:-/opt/local}"
VERSION="$(grep -m1 'set(VERSION' "$ROOT_DIR/CMakeLists.txt" | sed -E 's/.*VERSION ([0-9.]+).*/\1/')"

STAGE_DIR="$BUILD_DIR/macos-stage"
APP_DIR="$STAGE_DIR/Crossfire.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
DATADIR="$RESOURCES_DIR/share/crossfire-client"

echo "==> Cleaning previous staging directory"
rm -rf "$STAGE_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"

echo "==> Installing build output into app bundle"
DESTDIR="$STAGE_DIR/dest" cmake --install "$BUILD_DIR" --prefix /Crossfire.app/Contents/Resources
# cmake's GNUInstallDirs places the binary in <prefix>/bin; move pieces into
# the bundle layout (binary -> Contents/MacOS, data -> Contents/Resources).
mkdir -p "$MACOS_DIR"
cp "$STAGE_DIR/dest/Crossfire.app/Contents/Resources/bin/crossfire-client-gtk3" "$MACOS_DIR/crossfire-client-gtk3"
mkdir -p "$RESOURCES_DIR/share"
cp -R "$STAGE_DIR/dest/Crossfire.app/Contents/Resources/share/." "$RESOURCES_DIR/share/"
rm -rf "$STAGE_DIR/dest"

echo "==> Writing Info.plist"
sed "s/@VERSION@/$VERSION/" "$ROOT_DIR/macos/Info.plist.in" > "$CONTENTS_DIR/Info.plist"
echo -n "APPL????" > "$CONTENTS_DIR/PkgInfo"

echo "==> Generating application icon"
ICONSET="$STAGE_DIR/crossfire-client.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    src="$ROOT_DIR/pixmaps/48x48.png"
    [ "$size" -le 32 ] && [ -f "$ROOT_DIR/pixmaps/${size}x${size}.png" ] && src="$ROOT_DIR/pixmaps/${size}x${size}.png"
    sips -z "$size" "$size" "$src" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    sips -z $((size * 2)) $((size * 2)) "$src" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RESOURCES_DIR/crossfire-client.icns"
rm -rf "$ICONSET"

echo "==> Copying license"
cp "$ROOT_DIR/COPYING" "$STAGE_DIR/COPYING.txt"

echo "==> Bundling GTK loadable modules (gdk-pixbuf, immodules, printbackends)"
GTK_BINARY_VERSION="$(pkg-config --variable=gtk_binary_version gtk+-3.0)"
GDK_PIXBUF_VERSION="$(pkg-config --variable=gdk_pixbuf_binary_version gdk-pixbuf-2.0)"

PIXBUF_SRC="$MACPORTS_PREFIX/lib/gdk-pixbuf-2.0/$GDK_PIXBUF_VERSION/loaders"
PIXBUF_DST="$RESOURCES_DIR/lib/gdk-pixbuf-2.0/$GDK_PIXBUF_VERSION/loaders"
mkdir -p "$PIXBUF_DST"
for so in "$PIXBUF_SRC"/*.so; do
    cp "$so" "$PIXBUF_DST/"
done

IMMODULES_SRC="$MACPORTS_PREFIX/lib/gtk-3.0/$GTK_BINARY_VERSION/immodules"
IMMODULES_DST="$RESOURCES_DIR/lib/gtk-3.0/$GTK_BINARY_VERSION/immodules"
mkdir -p "$IMMODULES_DST"
for so in "$IMMODULES_SRC"/*.so; do
    cp "$so" "$IMMODULES_DST/"
done

echo "==> Generating module caches"
# Generate caches while the copied .so files still link against the
# MacPorts-installed libraries (which are resolvable on disk), then rewrite
# the paths in the cache to point at the bundled copies. dylibbundler runs
# afterwards and rewrites the .so files themselves to use @executable_path.
GDK_PIXBUF_MODULEDIR="$PIXBUF_DST" "$MACPORTS_PREFIX/bin/gdk-pixbuf-query-loaders" \
    | sed "s|$PIXBUF_DST|@executable_path/../Resources/lib/gdk-pixbuf-2.0/$GDK_PIXBUF_VERSION/loaders|g" \
    > "$RESOURCES_DIR/lib/gdk-pixbuf-2.0/$GDK_PIXBUF_VERSION/loaders.cache"

"$MACPORTS_PREFIX/bin/gtk-query-immodules-3.0" "$IMMODULES_DST"/*.so \
    | sed "s|$IMMODULES_DST|@executable_path/../Resources/lib/gtk-3.0/$GTK_BINARY_VERSION/immodules|g" \
    > "$RESOURCES_DIR/lib/gtk-3.0/$GTK_BINARY_VERSION/immodules.cache"

echo "==> Bundling all shared library dependencies with dylibbundler"
# Pass every binary/module that needs fixing in a single invocation: -od
# erases and recreates the output directory, so calling dylibbundler once
# per file would discard libraries collected for earlier files.
BUNDLE_TARGETS=("$MACOS_DIR/crossfire-client-gtk3")
for so in "$PIXBUF_DST"/*.so "$IMMODULES_DST"/*.so; do
    BUNDLE_TARGETS+=("$so")
done
BUNDLE_ARGS=()
for f in "${BUNDLE_TARGETS[@]}"; do
    BUNDLE_ARGS+=(-x "$f")
done
dylibbundler -od -b "${BUNDLE_ARGS[@]}" -d "$FRAMEWORKS_DIR" -p '@executable_path/../Frameworks'

echo "==> Copying GLib schemas"
mkdir -p "$RESOURCES_DIR/share/glib-2.0/schemas"
cp "$MACPORTS_PREFIX/share/glib-2.0/schemas/"org.gtk.*.gschema.xml "$RESOURCES_DIR/share/glib-2.0/schemas/" 2>/dev/null || true
glib-compile-schemas "$RESOURCES_DIR/share/glib-2.0/schemas"

echo "==> Copying icon theme (hicolor + Adwaita fallback)"
mkdir -p "$RESOURCES_DIR/share/icons"
for theme in hicolor Adwaita; do
    if [ -d "$MACPORTS_PREFIX/share/icons/$theme" ]; then
        cp -R "$MACPORTS_PREFIX/share/icons/$theme" "$RESOURCES_DIR/share/icons/"
    fi
done

echo "==> Creating empty GIO modules directory"
# GIO scans a modules directory at startup and dlopens everything in it. If we
# don't override this, it falls back to the MacPorts modules dir and loads
# modules linked against the system libgio/glib, producing a second GObject
# type system in the process (duplicate "GNotificationCenterDelegate" class,
# GDK_IS_PIXBUF() failures, etc). Pointing GIO_MODULE_DIR at an empty bundled
# directory avoids loading any external modules.
mkdir -p "$RESOURCES_DIR/lib/gio/modules"

echo "==> Writing launcher script"
mv "$MACOS_DIR/crossfire-client-gtk3" "$MACOS_DIR/crossfire-client-bin"
cat > "$MACOS_DIR/crossfire-client" <<'EOF'
#!/bin/bash
# Launcher: points GTK/GLib at the bundled module and schema directories so
# the app runs without a system-wide MacPorts/Homebrew GTK install.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RES="$DIR/../Resources"
export GDK_PIXBUF_MODULE_FILE="$(ls "$RES"/lib/gdk-pixbuf-2.0/*/loaders.cache 2>/dev/null | head -1)"
export GTK_IM_MODULE_FILE="$(ls "$RES"/lib/gtk-3.0/*/immodules.cache 2>/dev/null | head -1)"
export GSETTINGS_SCHEMA_DIR="$RES/share/glib-2.0/schemas"
export GIO_MODULE_DIR="$RES/lib/gio/modules"
export XDG_DATA_DIRS="$RES/share:${XDG_DATA_DIRS:-/usr/share}"
exec "$DIR/crossfire-client-bin" "$@"
EOF
chmod +x "$MACOS_DIR/crossfire-client"

echo "==> Creating DMG"
DMG_PATH="$BUILD_DIR/Crossfire-GTK3-Client-$VERSION-macOS.dmg"
DMG_SRC="$STAGE_DIR/dmg-src"
rm -rf "$DMG_SRC"
mkdir -p "$DMG_SRC"
cp -R "$APP_DIR" "$DMG_SRC/"
cp "$STAGE_DIR/COPYING.txt" "$DMG_SRC/"
ln -s /Applications "$DMG_SRC/Applications"
rm -f "$DMG_PATH"
# Build the .dmg directly with hdiutil. create-dmg relies on a Finder
# AppleScript pass for icon layout, which times out in headless/CI
# environments without a logged-in GUI session.
hdiutil create -volname "Crossfire $VERSION" -srcfolder "$DMG_SRC" -ov -format UDZO "$DMG_PATH"

echo "==> Done: $DMG_PATH"
