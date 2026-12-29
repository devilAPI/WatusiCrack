#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SOURCES="$ROOT/Sources"
OUTPUT=${1:-"$ROOT/build/WatusiCrack.dylib"}
OUTPUT_DIR=$(dirname "$OUTPUT")
OUTPUT_NAME=${OUTPUT##*/}
MIN_IOS=${MIN_IOS:-15.5}

mkdir -p "$OUTPUT_DIR"

if [ "$(uname -s)" = "Darwin" ] && command -v xcrun >/dev/null 2>&1; then
  SDK=${IOS_SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}
  xcrun --sdk iphoneos clang \
    -arch arm64 \
    -miphoneos-version-min="$MIN_IOS" \
    -O2 -fblocks -fPIC -fno-objc-arc \
    -I"$SOURCES" \
    -dynamiclib \
    -install_name "@executable_path/$OUTPUT_NAME" \
    -isysroot "$SDK" \
    -framework Foundation \
    -framework CoreFoundation \
    -lobjc \
    "$SOURCES"/*.m \
    -o "$OUTPUT"
else
  SDK=${IOS_SDK:-}
  if [ -z "$SDK" ]; then
    echo "IOS_SDK must point to an iPhoneOS SDK when building without Xcode." >&2
    exit 1
  fi

  WORK=$(mktemp -d "${TMPDIR:-/tmp}/watusicrack.XXXXXX")
  trap 'rm -rf "$WORK"' EXIT HUP INT TERM

  OBJECTS=""
  for SOURCE in "$SOURCES"/*.m; do
    OBJECT="$WORK/$(basename "$SOURCE" .m).o"
    clang --target="arm64-apple-ios${MIN_IOS}" -O2 -fblocks -fPIC -fno-objc-arc \
      -I"$SOURCES" -isysroot "$SDK" -c "$SOURCE" -o "$OBJECT"
    OBJECTS="$OBJECTS $OBJECT"
  done

  # shellcheck disable=SC2086
  ld64.lld -dylib -arch arm64 -platform_version ios "$MIN_IOS" "${IOS_SDK_VERSION:-16.5}" \
    -install_name "@executable_path/$OUTPUT_NAME" \
    -syslibroot "$SDK" \
    -L"$SDK/usr/lib" \
    -L"$SDK/System/Library/Frameworks" \
    -lSystem \
    -framework Foundation \
    -framework CoreFoundation \
    -lobjc \
    -o "$OUTPUT" $OBJECTS

  rm -rf "$WORK"
  trap - EXIT HUP INT TERM
fi

if [ -n "${LDID:-}" ]; then
  SIGNER=$LDID
  SIGNER_KIND=ldid
elif command -v ldid >/dev/null 2>&1; then
  SIGNER=ldid
  SIGNER_KIND=ldid
elif [ "$(uname -s)" = "Darwin" ] && command -v codesign >/dev/null 2>&1; then
  SIGNER=codesign
  SIGNER_KIND=codesign
else
  echo "No signing tool found. Install ldid or set LDID=/path/to/ldid." >&2
  exit 1
fi

case "$SIGNER_KIND" in
  codesign)
    "$SIGNER" --force --sign - --timestamp=none "$OUTPUT"
    ;;
  ldid)
    "$SIGNER" -S -Cadhoc -Hsha256 "$OUTPUT"
    ;;
esac

echo "Built $OUTPUT"
