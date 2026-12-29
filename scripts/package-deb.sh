#!/bin/sh
set -eu

if [ "$#" -lt 3 ]; then
  echo "Usage: $0 <WatusiCrack.dylib> <output-dir> <version>" >&2
  exit 1
fi

DYLIB=$1
OUTDIR=$2
VERSION=$3
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
PLIST="$ROOT/packaging/WatusiCrack.plist"

if [ ! -f "$DYLIB" ]; then
  echo "Dylib not found: $DYLIB" >&2
  exit 1
fi

mkdir -p "$OUTDIR"

make_tar_gz() {
  SRC=$1
  ENTRY=$2
  DEST=$3
  if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    COPYFILE_DISABLE=1 tar -C "$SRC" --owner=0 --group=0 --numeric-owner -cf - "$ENTRY" | gzip -n > "$DEST"
  elif tar --uid 0 --gid 0 --uname root --gname root -cf /dev/null -T /dev/null 2>/dev/null; then
    COPYFILE_DISABLE=1 tar -C "$SRC" --uid 0 --gid 0 --uname root --gname root -cf - "$ENTRY" | gzip -n > "$DEST"
  else
    COPYFILE_DISABLE=1 tar -C "$SRC" -cf - "$ENTRY" | gzip -n > "$DEST"
  fi
}

package_variant() {
  ARCH=$1
  PREFIX=$2
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/watusicrack-deb.XXXXXX")
  DATA_ROOT="$WORK/root"
  DEST="$DATA_ROOT/$PREFIX/Library/MobileSubstrate/DynamicLibraries"

  mkdir -p "$DATA_ROOT/DEBIAN" "$DEST"
  chmod 0755 "$WORK" "$DATA_ROOT" "$DATA_ROOT/DEBIAN"
  install -m 0644 "$DYLIB" "$DEST/WatusiCrack.dylib"
  install -m 0644 "$PLIST" "$DEST/WatusiCrack.plist"

  SIZE=$(du -sk "$DEST" | cut -f1)
  cat > "$DATA_ROOT/DEBIAN/control" <<EOF
Package: com.devilapi.watusicrack
Name: WatusiCrack
Version: $VERSION
Architecture: $ARCH
Maintainer: devilAPI
Author: devilAPI
Section: Tweaks
Priority: optional
Installed-Size: $SIZE
Description: WatusiCrack $VERSION dylib-only tweak for specific Watusi 2.0 / regular WhatsApp binary layouts
EOF
  chmod 0644 "$DATA_ROOT/DEBIAN/control"

  OUTDIR_ABS=$(CDPATH='' cd -- "$OUTDIR" && pwd)
  PKG="$OUTDIR_ABS/com.devilapi.watusicrack_${VERSION}_${ARCH}.deb"
  rm -f "$PKG"
  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb --build --root-owner-group "$DATA_ROOT" "$PKG" >/dev/null
  else
    # Portable .deb writer for environments without dpkg (e.g. macOS CI runners).
    AR_DIR="$WORK/ar"
    mkdir -p "$AR_DIR"
    printf '2.0\n' > "$AR_DIR/debian-binary"
    make_tar_gz "$DATA_ROOT/DEBIAN" "." "$AR_DIR/control.tar.gz"
    if [ -n "$PREFIX" ]; then
      DATA_TOP=${PREFIX%%/*}
    else
      DATA_TOP=Library
    fi
    make_tar_gz "$DATA_ROOT" "./$DATA_TOP" "$AR_DIR/data.tar.gz"
    if ! (CDPATH='' cd "$AR_DIR" && ar -rcS "$PKG" debian-binary control.tar.gz data.tar.gz) >/dev/null 2>&1; then
      rm -f "$PKG"
      (CDPATH='' cd "$AR_DIR" && ar -rc "$PKG" debian-binary control.tar.gz data.tar.gz) >/dev/null
    fi
  fi
  rm -rf "$WORK"
  echo "Packaged $PKG"
}

package_variant iphoneos-arm ""
package_variant iphoneos-arm64 "var/jb"
install -m 0644 "$DYLIB" "$OUTDIR/WatusiCrack.dylib"
