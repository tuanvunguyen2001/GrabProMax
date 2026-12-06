#!/usr/bin/env bash
# Kiểm tra dylib trước khi đưa vào app. Chạy sau scripts/build.sh.
#   bash scripts/verify.sh out/libCoreAnalyticsExt.dylib
set -euo pipefail

F="${1:-out/libCoreAnalyticsExt.dylib}"
EXPECT_INTERPOSE="${WITH_INTERPOSE:-0}"

fail() { echo "FAIL: $*"; exit 1; }
[ -s "$F" ] || fail "không có file hoặc file rỗng: $F"

echo "=== file ==="
file "$F"

echo "=== arch ==="
lipo -info "$F"
lipo -info "$F" | grep -q arm64 || fail "không phải arm64"

echo "=== platform ==="
otool -l "$F" | grep -A4 LC_BUILD_VERSION | grep -E "platform|minos" || fail "thiếu LC_BUILD_VERSION"

echo "=== install_name ==="
IDN="$(otool -D "$F" | tail -1)"
echo "LC_ID_DYLIB = $IDN"
case "$IDN" in
  @executable_path/Frameworks/*) : ;;
  *) fail "install_name không phải @executable_path/Frameworks/..." ;;
esac

echo "=== link libs ==="
otool -L "$F"

if otool -L "$F" | grep -Eiq 'substrate|ellekit|cydia|frida|rocketbootstrap|libhooker|orion|tweakinject'; then
  fail "dylib link thư viện jailbreak"
fi
if otool -L "$F" | grep -Eq 'UIKit|DeviceCheck|/Security\.framework'; then
  echo "(note) dylib vẫn link UIKit/Security — không chết, nhưng bản 3.0 không cần"
fi

echo "=== section __interpose ==="
if otool -l "$F" | grep -q "__interpose"; then
  if [ "$EXPECT_INTERPOSE" = "1" ]; then
    echo "có __interpose (đúng vì WITH_INTERPOSE=1)"
  else
    fail "có section __interpose nhưng build mặc định phải KHÔNG có"
  fi
else
  if [ "$EXPECT_INTERPOSE" = "1" ]; then
    fail "WITH_INTERPOSE=1 nhưng không thấy section __interpose — interpose sẽ im lặng không chạy"
  fi
  echo "không có __interpose (đúng cho bản mặc định)"
fi

echo "=== symbol ngoài (rút gọn) ==="
nm -u "$F" | sed -n '1,40p'

echo "OK: $F"
