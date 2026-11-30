#!/bin/bash
# Build croisé de Garage pour Synology DS214 (armv7, glibc 2.26).
# Usage : ./build.sh [tag]        ex. ./build.sh v2.6.0
# Prérequis : rustup + target armv7, zig dans /opt/zig, cargo-zigbuild, protobuf-compiler.
# Détail et justification : ../BUILD.md
set -euo pipefail

TAG="${1:-v2.6.0}"
WORK="${WORK:-/opt/garage}"
TRIPLE="armv7-unknown-linux-gnueabihf"
VENDOR="/opt/vendor-parking_lot_core"

command -v zig >/dev/null        || { echo "zig introuvable (cf. BUILD.md §1)"; exit 1; }
command -v cargo-zigbuild >/dev/null || { echo "cargo-zigbuild introuvable"; exit 1; }
command -v protoc >/dev/null     || { echo "protobuf-compiler introuvable"; exit 1; }

# 1. source au tag demandé
if [ ! -d "$WORK/.git" ]; then
  git clone --depth 1 --branch "$TAG" https://git.deuxfleurs.fr/Deuxfleurs/garage "$WORK"
else
  git -C "$WORK" fetch --depth 1 origin "refs/tags/$TAG:refs/tags/$TAG" && git -C "$WORK" checkout -f "$TAG"
fi
cd "$WORK"

# 2. patch parking_lot_core : sans lui, db_engine = "sqlite" panique (futex EINVAL)
#    appliqué seulement si le crate est présent et n'a pas déjà été corrigé en amont
SRC=$(ls -d "$HOME"/.cargo/registry/src/index.crates.io-*/parking_lot_core-0.10.0 2>/dev/null | head -1 || true)
if [ -n "$SRC" ] && ! grep -q 'Err(libc::EINVAL)' "$SRC/src/thread_parker/linux.rs"; then
  echo ">> patch parking_lot_core"
  rm -rf "$VENDOR" && mkdir -p "$VENDOR"
  cp -r "$SRC"/. "$VENDOR"/ && chmod -R u+w "$VENDOR"
  perl -0pi -e 's/Err\(libc::ENOSYS\) => \{/Err(libc::ENOSYS) | Err(libc::EINVAL) => {/' \
      "$VENDOR/src/thread_parker/linux.rs"
  grep -q 'libc::EINVAL' "$VENDOR/src/thread_parker/linux.rs" || { echo "patch non appliqué"; exit 1; }
  if ! grep -q 'parking_lot_core' Cargo.toml; then
    printf '\n[patch.crates-io]\nparking_lot_core = { path = "%s" }\n' "$VENDOR" >> Cargo.toml
  fi
else
  echo ">> parking_lot_core absent du registre ou déjà corrigé : build sans patch"
fi

# 3. build — le suffixe .2.26 est le point critique, il pinne la glibc du NAS
cargo zigbuild --release --target "$TRIPLE.2.26"

OUT="target/$TRIPLE/release/garage"
ls -l "$OUT"
echo
echo "Produit : $WORK/$OUT"
echo "Vérifier sur le NAS : ./garage --version  → doit afficher la version, sans panique time.rs"
