#!/bin/sh
# Package the Nix build of Leech as a portable Linux tarball.
#
# Usage: scripts/package-linux.sh VERSION ARCH [NIX_RESULT]
#   VERSION     e.g. 0.1.2
#   ARCH        x86_64 or arm64 (used in the tarball name)
#   NIX_RESULT  output of `nix build .#default`, default ./result
#
# The Nix binary links libraries from /nix/store, which does not exist on a
# normal Linux install. This script bundles the binary, its dynamic loader
# and every library ldd resolves, rewrites the rpaths to $ORIGIN-relative
# paths, and adds a small launcher that runs the bundled loader. The result
# needs no Nix and no particular glibc version; it still needs a Vulkan
# driver and a Wayland or X11 session for the graphical view.
set -eu

version=${1:?usage: package-linux.sh VERSION ARCH [NIX_RESULT]}
arch=${2:?usage: package-linux.sh VERSION ARCH [NIX_RESULT]}
result=${3:-result}
name="leech-$version-linux-$arch"
stage="dist/$name"

command -v patchelf >/dev/null 2>&1 || {
    echo "package-linux.sh: patchelf is required" >&2
    exit 1
}
[ -d "$result/bin" ] || {
    echo "package-linux.sh: $result/bin not found; run: nix build .#default" >&2
    exit 1
}

# makeWrapper leaves the real ELF next to the wrapper script.
if [ -e "$result/bin/.leech-wrapped" ]; then
    real="$result/bin/.leech-wrapped"
else
    real="$result/bin/leech"
fi

rm -rf "$stage"
mkdir -p "$stage/bin" "$stage/lib" "$stage/share/applications" \
    "$stage/share/fontconfig" "$stage/share/leech"
cp "$real" "$stage/bin/leech.bin"
chmod 755 "$stage/bin/leech.bin"

interpreter=$(patchelf --print-interpreter "$stage/bin/leech.bin")
loader=$(basename "$interpreter")
echo "interpreter: $interpreter"

# Bundle every library ldd resolves, including the dynamic loader itself.
ldd "$stage/bin/leech.bin" | awk '/=> \// {print $3} /^[[:space:]]*\// {print $1}' |
while IFS= read -r lib; do
    base=$(basename "$lib")
    [ -e "$stage/lib/$base" ] && continue
    cp -L "$lib" "$stage/lib/$base"
    chmod u+w "$stage/lib/$base"
    echo "bundled: $base"
done
[ -e "$stage/lib/$loader" ] || {
    echo "package-linux.sh: loader $loader was not bundled" >&2
    exit 1
}

# $ORIGIN rpaths (DT_RPATH, so dlopen'ed libraries such as libvulkan are
# found too) instead of /nix/store paths. No LD_LIBRARY_PATH: child
# processes such as xdg-open and git must keep using the system libraries.
patchelf --force-rpath --set-rpath '$ORIGIN/../lib' "$stage/bin/leech.bin"
for lib in "$stage"/lib/*.so*; do
    case "$(basename "$lib")" in
        ld-*) continue ;;
    esac
    patchelf --force-rpath --set-rpath '$ORIGIN' "$lib" 2>/dev/null || true
done

# libxkbcommon looks for keyboard data under its build prefix; ship the
# data from the Nix closure and point XKB_CONFIG_ROOT at it in the launcher.
if command -v nix-store >/dev/null 2>&1; then
    xkb_pkg=$(nix-store -q --requisites "$result" 2>/dev/null |
        grep -E -- '-xkeyboard-config-[0-9]' | head -n 1 || true)
    if [ -n "$xkb_pkg" ] && [ -d "$xkb_pkg/share/X11/xkb" ]; then
        mkdir -p "$stage/share/X11"
        cp -R "$xkb_pkg/share/X11/xkb" "$stage/share/X11/xkb"
        chmod -R u+w "$stage/share/X11/xkb"
        echo "bundled: xkeyboard-config data"
    fi
fi

cp packaging/Leech.svg "$stage/share/leech/Leech.svg"
cp LICENSE README.md "$stage/"

cat > "$stage/share/applications/leech.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=Leech
Comment=Find large files, review worktrees and clear build caches
Exec=leech %f
Icon=leech
Terminal=false
Categories=Utility;FileTools;
Keywords=disk;cleanup;cache;storage;
DESKTOP

# The bundled fontconfig would look for its config in /nix/store. Point it
# at the system font directories instead.
cat > "$stage/share/fontconfig/fonts.conf" <<'FONTS'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <dir>/usr/share/fonts</dir>
  <dir>/usr/local/share/fonts</dir>
  <dir prefix="xdg">fonts</dir>
  <dir>~/.fonts</dir>
  <cachedir prefix="xdg">fontconfig</cachedir>
  <cachedir>~/.cache/fontconfig</cachedir>
  <match target="pattern">
    <test qual="any" name="family"><string>sans-serif</string></test>
    <edit name="family" mode="prepend" binding="strong">
      <string>DejaVu Sans</string><string>Liberation Sans</string>
      <string>Noto Sans</string><string>Ubuntu</string>
    </edit>
  </match>
  <match target="pattern">
    <test qual="any" name="family"><string>monospace</string></test>
    <edit name="family" mode="prepend" binding="strong">
      <string>DejaVu Sans Mono</string><string>Liberation Mono</string>
      <string>Noto Sans Mono</string><string>Ubuntu Mono</string>
    </edit>
  </match>
</fontconfig>
FONTS

cat > "$stage/leech" <<LAUNCHER
#!/bin/sh
# Leech launcher: runs the bundled binary with its bundled loader and
# libraries, so no Nix store or specific glibc version is required.
self=\$(readlink -f -- "\$0")
dir=\$(dirname -- "\$self")

if [ -z "\${XKB_CONFIG_ROOT:-}" ] && [ -d "\$dir/share/X11/xkb" ]; then
    XKB_CONFIG_ROOT="\$dir/share/X11/xkb"
    export XKB_CONFIG_ROOT
fi
if [ -z "\${FONTCONFIG_FILE:-}" ]; then
    FONTCONFIG_FILE="\$dir/share/fontconfig/fonts.conf"
    export FONTCONFIG_FILE
fi
if [ -z "\${LOCALE_ARCHIVE:-}" ] && [ -e /usr/lib/locale/locale-archive ]; then
    LOCALE_ARCHIVE=/usr/lib/locale/locale-archive
    export LOCALE_ARCHIVE
fi
# The bundled Vulkan loader may not search the usual system ICD folders.
if [ -z "\${VK_DRIVER_FILES:-}" ] && [ -z "\${VK_ICD_FILENAMES:-}" ]; then
    icds=""
    for f in /etc/vulkan/icd.d/*.json /usr/share/vulkan/icd.d/*.json \\
             /usr/local/share/vulkan/icd.d/*.json \\
             "\$HOME"/.local/share/vulkan/icd.d/*.json; do
        [ -e "\$f" ] || continue
        icds="\${icds:+\$icds:}\$f"
    done
    if [ -n "\$icds" ]; then
        VK_DRIVER_FILES=\$icds
        export VK_DRIVER_FILES
    fi
fi

exec "\$dir/lib/$loader" "\$dir/bin/leech.bin" "\$@"
LAUNCHER
chmod 755 "$stage/leech"

cat > "$stage/install.sh" <<'INSTALL'
#!/bin/sh
# Install Leech for the current user (or into PREFIX given as $1).
set -eu
prefix=${1:-"$HOME/.local"}
src=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

mkdir -p "$prefix/lib/leech" "$prefix/bin" \
    "$prefix/share/applications" \
    "$prefix/share/icons/hicolor/scalable/apps"
cp -R "$src/bin" "$src/lib" "$src/share" "$prefix/lib/leech/"
cp "$src/leech" "$prefix/lib/leech/leech"
chmod 755 "$prefix/lib/leech/leech"
ln -sf "$prefix/lib/leech/leech" "$prefix/bin/leech"
cp "$src/share/leech/Leech.svg" \
    "$prefix/share/icons/hicolor/scalable/apps/leech.svg"
sed -e "s|^Exec=.*|Exec=$prefix/bin/leech %f|" \
    -e "s|^Icon=.*|Icon=$prefix/share/icons/hicolor/scalable/apps/leech.svg|" \
    "$src/share/applications/leech.desktop" \
    > "$prefix/share/applications/leech.desktop"

echo "Installed Leech to $prefix/lib/leech"
echo "Run it with: leech \"\$HOME\""
case ":$PATH:" in
    *":$prefix/bin:"*) ;;
    *) echo "Note: $prefix/bin is not on your PATH yet." ;;
esac
INSTALL
chmod 755 "$stage/install.sh"

tar -czf "dist/$name.tar.gz" -C dist "$name"
(cd dist && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256")
rm -rf "$stage"
ls -lh "dist/$name.tar.gz"
cat "dist/$name.tar.gz.sha256"
