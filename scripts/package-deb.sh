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

package_variant() {
  ARCH=$1
  PREFIX=$2
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/watusicrack-deb.XXXXXX")
  DEST="$WORK/$PREFIX/Library/MobileSubstrate/DynamicLibraries"

  mkdir -p "$WORK/DEBIAN" "$DEST"
  chmod 0755 "$WORK" "$WORK/DEBIAN"
  install -m 0644 "$DYLIB" "$DEST/WatusiCrack.dylib"
  install -m 0644 "$PLIST" "$DEST/WatusiCrack.plist"

  SIZE=$(du -sk "$DEST" | cut -f1)
  cat > "$WORK/DEBIAN/control" <<EOF
Package: com.devilapi.watusicrack
Name: WatusiCrack
Version: $VERSION
Architecture: $ARCH
Maintainer: devilAPI
Author: devilAPI
Section: Tweaks
Priority: optional
Installed-Size: $SIZE
Description: WatusiCrack tweak for Watusi 2.0 / WhatsApp 26.49.75
EOF
  chmod 0644 "$WORK/DEBIAN/control"

  PKG="$OUTDIR/com.devilapi.watusicrack_${VERSION}_${ARCH}.deb"
  dpkg-deb --build --root-owner-group "$WORK" "$PKG" >/dev/null
  rm -rf "$WORK"
  echo "Packaged $PKG"
}

package_variant iphoneos-arm ""
package_variant iphoneos-arm64 "var/jb"
install -m 0644 "$DYLIB" "$OUTDIR/WatusiCrack.dylib"
