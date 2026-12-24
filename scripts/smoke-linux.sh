#!/bin/sh
# Smoke-test the single-file Linux binary in a clean environment (no Nix
# store, no Leech build dependencies). Run inside a stock container image:
#   docker run --rm -v "$PWD/dist:/dist:ro" -v "$PWD/scripts:/scripts:ro" \
#       ubuntu:24.04 sh /scripts/smoke-linux.sh /dist/leech-*-linux-x86_64
set -eu

binary=${1:?usage: smoke-linux.sh BINARY}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# It must be one executable ELF file.
[ -x "$binary" ] || { echo "smoke: $binary is not executable" >&2; exit 1; }
magic=$(head -c 4 "$binary" | od -An -tx1 | tr -d ' \n')
[ "$magic" = "7f454c46" ] || { echo "smoke: $binary is not an ELF" >&2; exit 1; }
cp "$binary" "$work/leech"
chmod 755 "$work/leech"

export HOME="$work/home"
export XDG_CACHE_HOME="$work/cache"
mkdir -p "$HOME"

# A sample tree with a cleanup candidate, scanned without a window.
sample="$work/sample"
mkdir -p "$sample/node_modules/pkg" "$sample/project/target"
head -c 2000000 /dev/zero > "$sample/node_modules/pkg/bundle.js"
printf '{"name":"sample"}' > "$sample/package.json"
printf '[package]' > "$sample/project/Cargo.toml"
head -c 65536 /dev/zero > "$sample/project/target/build"

if ! "$work/leech" "$sample" --time > "$work/scan.txt"; then
    echo "smoke: first run failed; extracted tree:" >&2
    find "$XDG_CACHE_HOME" | head -n 50 >&2
    exit 1
fi
cat "$work/scan.txt"
grep -Eq '^[0-9]+ files,' "$work/scan.txt"
grep -q 'node_modules' "$work/scan.txt"

# Second run reuses the extracted payload and still works.
"$work/leech" "$sample" --time > "$work/scan2.txt"
grep -Eq '^[0-9]+ files,' "$work/scan2.txt"

# Every bundled library resolves through the bundled loader alone,
# with nothing coming from /nix/store.
extracted=$(echo "$XDG_CACHE_HOME"/leech/leech-*)
[ -d "$extracted" ] || { echo "smoke: payload was not extracted" >&2; exit 1; }
loader=$(echo "$extracted"/lib/ld-*.so*)
"$loader" --list "$extracted/bin/leech.bin" > "$work/ldd.txt"
cat "$work/ldd.txt"
if grep -q 'not found' "$work/ldd.txt"; then
    echo "smoke: unresolved libraries" >&2
    exit 1
fi
# The interpreter line is labelled with its original /nix/store path but
# resolves to the bundled loader; only a library resolved from the store
# (right-hand side of =>) is a leak.
if grep -q '=> /nix/store' "$work/ldd.txt"; then
    echo "smoke: still resolving libraries from /nix/store" >&2
    exit 1
fi

# A missing root is an error, not an empty scan.
if "$work/leech" "$work/does-not-exist" --time > "$work/bad.txt" 2>&1; then
    echo "smoke: missing root unexpectedly succeeded" >&2
    exit 1
fi
grep -q 'does not exist' "$work/bad.txt"

echo "smoke: OK ($binary)"
