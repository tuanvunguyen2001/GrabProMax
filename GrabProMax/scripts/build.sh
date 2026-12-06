#!/usr/bin/env bash
# Build libCoreAnalyticsExt.dylib cho iOS arm64.
#   WITH_INTERPOSE=1  → bật thêm tầng C (__interpose). Mặc định TẮT.
#   SRC=...           → file nguồn khác
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

DYLIB="${DYLIB_NAME:-libCoreAnalyticsExt.dylib}"
SRC="${SRC:-src/GrabFix.m}"
MIN_IOS="${MIN_IOS:-15.0}"
INSTALL_NAME="${INSTALL_NAME:-@executable_path/Frameworks/${DYLIB}}"
TEAM_ID="${TEAM_ID:-C9YMA892DM}"
BUNDLE_ID="${BUNDLE_ID:-com.x7f2k.grab1}"
WITH_INTERPOSE="${WITH_INTERPOSE:-0}"

command -v xcrun >/dev/null || { echo "cần macOS + Xcode Command Line Tools"; exit 1; }

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "SDK           : $SDK"
echo "target        : arm64 / iOS $MIN_IOS"
echo "install_name  : $INSTALL_NAME"
echo "source        : $SRC"
echo "interpose     : $WITH_INTERPOSE"

EXTRA=()
if [ "$WITH_INTERPOSE" = "1" ]; then
  EXTRA+=(-DCAE_WITH_INTERPOSE=1)
fi

mkdir -p out

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -miphoneos-version-min="$MIN_IOS" \
  -isysroot "$SDK" \
  -std=gnu11 \
  -fobjc-arc \
  -fblocks \
  -fapplication-extension \
  -O2 \
  -g0 \
  -Wall \
  -Wno-unused-parameter \
  -Wno-deprecated-declarations \
  -Wno-cast-function-type-mismatch \
  -Wno-unknown-warning-option \
  -dynamiclib \
  ${EXTRA[@]+"${EXTRA[@]}"} \
  -Wl,-install_name,"$INSTALL_NAME" \
  -Wl,-dead_strip \
  -Wl,-undefined,dynamic_lookup \
  -framework Foundation \
  -o "out/$DYLIB" "$SRC"

chmod 755 "out/$DYLIB"

# entitlements template cho bản clone (placeholders thay sau)
python3 - "$TEAM_ID" "$BUNDLE_ID" <<'PY'
import sys, os
team, bundle = sys.argv[1], sys.argv[2]
src = "entitlements/clone.entitlements"
if os.path.exists(src):
    txt = open(src, encoding="utf-8").read()
    txt = (txt.replace("__TEAM__", team)
              .replace("__BUNDLE__", bundle)
              .replace("__APP_ID__", "%s.com.grabtaxi.iphone" % team))
    open("out/clone.entitlements", "w", encoding="utf-8").write(txt)
    print("entitlements -> out/clone.entitlements")
PY

echo "built: out/$DYLIB"
ls -la "out/$DYLIB"
