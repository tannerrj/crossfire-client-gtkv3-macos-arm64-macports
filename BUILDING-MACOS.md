# Building on macOS (MacPorts + Quartz)

This document covers building the GTK3 client on macOS with
[MacPorts](https://www.macports.org/) and packaging it as a self-contained
`.app` / `.dmg` via `macos/build-dmg.sh`. It complements
`BUILDING-WINDOWS.md` and the Linux instructions in `README.md`.

---

## Dependencies

Install GTK3 and the rest of the build dependencies via MacPorts, **using the
Quartz variant** so the client runs natively without XQuartz/X11:

```bash
sudo port -N install glib2 +quartz
sudo port -N install libepoxy +quartz
sudo port -N install gtk3 +quartz
sudo port -N install vala cmake ninja pkgconfig libpng SDL2 SDL2_mixer curl
sudo port -N install dylibbundler
```

`+quartz` and `+x11` are mutually exclusive variants. If `gtk3`, `glib2`, or
`libepoxy` are already installed with `+x11` (e.g. from following a generic
MacPorts GTK guide), MacPorts will refuse to install the `+quartz` build of a
dependent port until its dependencies are also rebuilt with `+quartz`. Install
in the order above (`glib2` -> `libepoxy` -> `gtk3`) - each step rebuilds from
source and can take several minutes.

Without `+quartz`, GTK falls back to the X11 backend and the client will fail
at startup with `cannot open display` unless XQuartz is installed and running.

---

## Build

Same CMake/Ninja flow as Linux:

```bash
mkdir -p build && cd build
cmake .. -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build .
```

The output binary is `build/gtk-v2/src/crossfire-client-gtk3`. This binary
can be run directly from the build tree (it resolves `ui/`, `themes/`, and
`sounds/` relative to `CF_DATADIR`, which is correct when the working
directory is the source tree), but it is **not relocatable** - see the next
section for packaging it into a `.app`.

---

## Packaging: `macos/build-dmg.sh`

```bash
macos/build-dmg.sh [path-to-build-dir]
```

(defaults to `./build`). This script is macOS-only, is not part of the CMake
build, and assumes the dependencies above are installed. It:

1. Installs the cmake build output into a staging `Crossfire.app` bundle
   layout (`Contents/MacOS`, `Contents/Resources/share/crossfire-client`).
2. Writes `Contents/Info.plist` from `macos/Info.plist.in` and generates
   `crossfire-client.icns` from `pixmaps/*.png`.
3. Copies the GdkPixbuf loaders and GTK input-method modules into
   `Contents/Resources/lib/...` and regenerates their module caches with
   paths rewritten to `@executable_path/...`.
4. Runs `dylibbundler` once across the main binary and all copied `.so`
   modules, copying every linked dylib into `Contents/Frameworks` and
   rewriting load paths to `@executable_path/../Frameworks`.
5. Copies GLib schemas and the `hicolor`/`Adwaita` icon themes, and creates an
   **empty** `Contents/Resources/lib/gio/modules` directory (see below).
6. Writes a `Contents/MacOS/crossfire-client` launcher script that sets
   `GDK_PIXBUF_MODULE_FILE`, `GTK_IM_MODULE_FILE`, `GSETTINGS_SCHEMA_DIR`,
   `GIO_MODULE_DIR`, and `XDG_DATA_DIRS` to the bundled paths before
   `exec`-ing the real binary (`crossfire-client-bin`).
7. Builds `build/Crossfire-GTK3-Client-<version>-macOS.dmg` with `hdiutil`.

### Installing the `.dmg`

Double-clicking the `.dmg` mounts it as a disk image (a Finder window opens
showing `Crossfire.app` and an `Applications` shortcut) - this is normal.
Drag `Crossfire.app` onto the `Applications` shortcut to install.

### Gatekeeper / quarantine

Because the app is unsigned, macOS Gatekeeper quarantines it after copying
from the mounted `.dmg`, and "right-click -> Open" may not present a bypass.
Clear the quarantine flag after installing:

```bash
xattr -dr com.apple.quarantine /Applications/Crossfire.app
```

---

## Why a custom packaging script, and why Quartz

The GTK3 client links against dozens of MacPorts-installed shared libraries
(`libgtk-3`, `libglib`, `libgdk_pixbuf`, `libsdl2`, ...) which are not present
on a clean macOS system. `dylibbundler` resolves and copies this entire
dependency tree into the app bundle so it runs standalone. `create-dmg`'s
Finder-based icon layout pass requires a logged-in GUI session and times out
in headless/CI environments, so `build-dmg.sh` calls `hdiutil create` directly.

Building GTK3/glib2/libepoxy with `+quartz` lets GDK talk to macOS's native
windowing system (Quartz) instead of X11, so the packaged app does not require
XQuartz to be installed and running.

---

## Runtime data path resolution

Like the Windows port (`CF_DATADIR_RT` in `main.h`, see `AGENTS.md`), the
compile-time `CF_DATADIR` (`/usr/local/share/crossfire-client`) is not valid
once the binary is moved into `Crossfire.app/Contents/Resources/share/crossfire-client`.
On macOS (`#if defined(_WIN32) || defined(__APPLE__)` in `main.h`/`main.c`),
`cf_datadir_abs` is populated at startup from `_NSGetExecutablePath()`, and:

- `main.h`/`main.c`: `get_default_ui_path()` and `get_dialog_filename()` build
  `DEFAULT_UI`/`DIALOG_FILENAME` from `cf_datadir_abs` at runtime (these are
  function-call macros on macOS/Windows since `cf_datadir_abs` is a `char[]`,
  not a string literal that can be concatenated at compile time).
- `config.c`: `init_theme()` builds the default theme CSS path with
  `g_build_filename(CF_DATADIR_RT, "themes", "standard.css", NULL)`.
- `cfsndserv.c`: `cf_snd_init()` sets `$CF_SOUND_DIR` from
  `g_build_filename(cf_datadir_abs, "sounds", NULL)` instead of the
  compile-time `CF_SOUND_DIR` macro.

All three changes are guarded by `#if defined(_WIN32) || defined(__APPLE__)`
and leave the Linux/Windows code paths (`CF_DATADIR`/`CF_DATADIR_RT` as
compile-time/relative string literals) unchanged.

---

## Duplicate GObject type system (`GIO_MODULE_DIR`)

GIO scans a default modules directory at startup and `dlopen`s every module it
finds there. If left unset, this defaults to the MacPorts install
(`/opt/local/lib/gio/modules`), whose modules are linked against the
MacPorts `libgio`/`libglib`- separate copies from the ones bundled in
`Contents/Frameworks`. Loading both creates two GObject type registries in
the same process, which manifests as:

```
objc[...]: Class GNotificationCenterDelegate is implemented in both
  .../Crossfire.app/Contents/Frameworks/libgio-2.0.0.dylib (...) and
  /opt/local/lib/libgio-2.0.0.dylib (...).
Gtk-CRITICAL **: gtk_image_set_from_pixbuf: assertion
  'pixbuf == NULL || GDK_IS_PIXBUF (pixbuf)' failed
```

The launcher script sets `GIO_MODULE_DIR` to an empty bundled directory
(`Contents/Resources/lib/gio/modules`) so GIO loads no external modules.

---

## Known limitations

- The app bundle is unsigned and not notarized; users must clear the
  quarantine flag manually (see above).
- Only tested on Apple Silicon with MacPorts installed at `/opt/local`. If
  MacPorts is installed elsewhere, pass `MACPORTS_PREFIX=/path` as an
  environment variable to `build-dmg.sh`.
