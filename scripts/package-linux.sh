#!/bin/sh
# Package the Nix build of Leech as a single executable Linux binary.
#
# Usage: scripts/package-linux.sh VERSION ARCH [NIX_RESULT]
#   VERSION     e.g. 0.1.2
#   ARCH        x86_64 or arm64 (used in the file name)
#   NIX_RESULT  output of `nix build .#default`, default ./result
#
# The Nix binary links libraries from /nix/store, which does not exist on a
# normal Linux install. This script bundles the binary, its dynamic loader
# and every library ldd resolves, rewrites the rpaths to $ORIGIN-relative
# paths, and embeds the bundle as a payload in the statically linked
# onefile stub (scripts/onefile.c). The result is one file:
#   dist/leech-VERSION-linux-ARCH
# Download it, chmod +x, run it. No Nix, no FUSE, no particular glibc
# version; it still needs a Vulkan driver and a Wayland or X11 session
# for the graphical view.
set -eu

version=${1:?usage: package-linux.sh VERSION ARCH [NIX_RESULT]}
arch=${2:?usage: package-linux.sh VERSION ARCH [NIX_RESULT]}
result=${3:-result}
name="leech-$version-linux-$arch"
stage="dist/.stage-$name"
payload="dist/.payload-$name.tar.gz"
out="dist/$name"

command -v patchelf >/dev/null 2>&1 || {
    echo "package-linux.sh: patchelf is required" >&2
    exit 1
}
command -v "${CC:-cc}" >/dev/null 2>&1 || {
    echo "package-linux.sh: a C compiler is required" >&2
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

rm -rf "$stage" "$payload" "$out"
mkdir -p "$stage/bin" "$stage/lib" "$stage/share/fontconfig" \
    "$stage/share/leech"
cp "$real" "$stage/bin/leech.bin"
chmod 755 "$stage/bin/leech.bin"

interpreter=$(patchelf --print-interpreter "$stage/bin/leech.bin")
loader=$(basename "$interpreter")
echo "interpreter: $interpreter"

# Bundle every library ldd resolves, including the dynamic loader itself.
# Point ldd at the interpreter's own glibc first: the binary's rpath covers
# the desktop libraries but not glibc, so without this ldd would resolve
# libc/libm from the build machine's cache and bundle the wrong version.
# Ask the Nix loader itself, not the system ldd script (which would load
# the Nix glibc into the system loader and crash).
LD_LIBRARY_PATH="$(dirname "$interpreter")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$interpreter" --list "$stage/bin/leech.bin" > "$stage/.ldd"
cat "$stage/.ldd"
awk '/=> \// {print $3} /^[[:space:]]*\// {print $1}' "$stage/.ldd" \
    > "$stage/.libs"
while IFS= read -r lib; do
    case "$lib" in
        /nix/store/*) ;;
        *)
            echo "package-linux.sh: system library leaked into bundle: $lib" >&2
            exit 1
            ;;
    esac
    base=$(basename "$lib")
    [ -e "$stage/lib/$base" ] && continue
    cp -L "$lib" "$stage/lib/$base"
    chmod u+w "$stage/lib/$base"
    echo "bundled: $base <- $lib"
done < "$stage/.libs"
rm -f "$stage/.ldd" "$stage/.libs"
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

# wgpu dlopens libvulkan.so (unversioned); ldd only resolves the soname.
if [ -e "$stage/lib/libvulkan.so.1" ] && [ ! -e "$stage/lib/libvulkan.so" ]; then
    ln -s libvulkan.so.1 "$stage/lib/libvulkan.so"
fi

# libxkbcommon looks for keyboard data under its build prefix; ship the
# data from the Nix closure. The onefile stub points XKB_CONFIG_ROOT at it.
if command -v nix-store >/dev/null 2>&1; then
    xkb_pkg=$(nix-store -q --requisites "$result" 2>/dev/null |
        grep -E -- '-xkeyboard-config-[0-9]' | head -n 1 || true)
    if [ -n "$xkb_pkg" ] && [ -d "$xkb_pkg/share/X11/xkb" ]; then
        mkdir -p "$stage/share/X11"
        cp -RL "$xkb_pkg/share/X11/xkb" "$stage/share/X11/xkb"
        chmod -R u+w "$stage/share/X11/xkb"
        echo "bundled: xkeyboard-config data"
    fi
fi

cp packaging/Leech.svg "$stage/share/leech/Leech.svg"
cp LICENSE README.md "$stage/share/leech/"

# The bundled fontconfig would look for its config in /nix/store. Point it
# at the system font directories instead (the stub sets FONTCONFIG_FILE).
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

# Payload: the bundle as a gzipped ustar archive (the stub parses ustar).
tar --format=ustar --sort=name --owner=0 --group=0 --numeric-owner \
    -czf "$payload" -C "$stage" .
payload_id=$(sha256sum "$payload" | cut -c1-16)
echo "payload: $(wc -c < "$payload") bytes, id $payload_id"

# Single executable: static stub + payload + 32-byte footer.
"${CC:-cc}" -O2 -Os -static -s \
    -DLEECH_VERSION="\"$version\"" \
    -DLEECH_ARCH="\"$arch\"" \
    -DLEECH_PAYLOAD_ID="\"$payload_id\"" \
    -DLEECH_LOADER="\"$loader\"" \
    -o "$out" scripts/onefile.c -lz
stub_size=$(wc -c < "$out")
cat "$payload" >> "$out"
python3 - "$out" "$stub_size" "$(wc -c < "$payload")" <<'PY'
import struct, sys
path, offset, size = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "ab") as f:
    f.write(b"LEECH-ONEFILE-1\0" + struct.pack("<QQ", offset, size))
PY
chmod 755 "$out"
rm -rf "$stage" "$payload"

(cd dist && sha256sum "$name" > "$name.sha256")
ls -lh "$out"
cat "dist/$name.sha256"
