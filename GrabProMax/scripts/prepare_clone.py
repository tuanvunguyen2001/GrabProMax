#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
prepare_clone.py — đóng gói 1 bản clone Grab từ IPA gốc (đường TrollStore).

Việc nó làm, đúng thứ tự:
  1. tìm .app, đọc CFBundleExecutable (không đoán theo tên thư mục)
  2. (tuỳ chọn) xoá PlugIns / Watch — tránh lệch entitlements giữa app và appex
  3. sửa CFBundleIdentifier + CFBundleDisplayName
  4. xoá _CodeSignature + embedded.mobileprovision
  5. nhúng dylib vào Frameworks/ + chèn LC_LOAD_DYLIB (insert_dylib)
  6. tạo entitlements (original / clone / min)
  7. ký ldid: con trước, binary chính sau
  8. verify + đóng zip

Ví dụ:
  python3 scripts/prepare_clone.py \
      --payload work/Payload \
      --bundle-id com.x7f2k.grab1 --name "Grab 1" --team C9YMA892DM \
      --dylib out/libCoreAnalyticsExt.dylib \
      --ent-source original \
      --insert-dylib /tmp/insert_dylib --ldid "$(which ldid)" \
      --out Grab-Clone.ipa
"""

import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile

PLACEHOLDER_PREFIXES = ("__",)


def info(msg):
    print("[*] " + msg, flush=True)


def ok(msg):
    print("[ok] " + msg, flush=True)


def warn(msg):
    print("[!!] " + msg, flush=True)


def die(msg):
    print("[XX] " + msg, flush=True)
    sys.exit(1)


def run(cmd, **kw):
    print("    $ " + " ".join(cmd), flush=True)
    return subprocess.run(cmd, check=True, **kw)


def load_plist(path):
    with open(path, "rb") as f:
        return plistlib.load(f)


def save_plist(obj, path, fmt=plistlib.FMT_BINARY):
    with open(path, "wb") as f:
        plistlib.dump(obj, f, fmt=fmt)


def find_app(payload_dir):
    cands = [d for d in os.listdir(payload_dir) if d.endswith(".app")]
    if not cands:
        die("không thấy .app trong Payload/")
    if len(cands) > 1:
        die("có nhiều .app trong Payload/: %s" % ", ".join(cands))
    return os.path.join(payload_dir, cands[0])


def is_macho(path):
    try:
        with open(path, "rb") as f:
            head = f.read(4)
    except OSError:
        return False
    return head in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe",
                    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca")


def has_dylib(binary, name):
    """otool nếu có, không thì đọc thẳng chuỗi trong Mach-O."""
    try:
        out = subprocess.run(["otool", "-L", binary], capture_output=True, text=True)
        if out.returncode == 0:
            return name in out.stdout
    except (FileNotFoundError, OSError):
        pass
    try:
        with open(binary, "rb") as f:
            return name.encode() in f.read()
    except OSError:
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--payload", required=True, help="thư mục Payload/ đã giải nén")
    ap.add_argument("--bundle-id", required=True)
    ap.add_argument("--name", default="Grab 1")
    ap.add_argument("--team", default="C9YMA892DM")
    ap.add_argument("--orig-app-id", default="com.grabtaxi.iphone",
                    help="App ID gốc KHÔNG kèm team id")
    ap.add_argument("--dylib", default="", help="để trống = không nhúng dylib")
    ap.add_argument("--ent-source", choices=["original", "clone", "min"], default="clone")
    ap.add_argument("--ent-template", default="entitlements/clone.entitlements")
    ap.add_argument("--insert-dylib", default="")
    ap.add_argument("--ldid", default="")
    ap.add_argument("--keep-extensions", action="store_true",
                    help="giữ PlugIns/Watch (mặc định xoá)")
    ap.add_argument("--isolate-app-id", action="store_true",
                    help="đổi luôn application-identifier sang bundle clone "
                         "(cách ly tuyệt đối, nhưng App Attest sẽ lệch rpId)")
    ap.add_argument("--out", default="Grab-Clone.ipa")
    args = ap.parse_args()

    app = find_app(args.payload)
    info("app: %s" % app)

    plist_path = os.path.join(app, "Info.plist")
    pl = load_plist(plist_path)
    exe = pl.get("CFBundleExecutable")
    if not exe:
        die("Info.plist không có CFBundleExecutable")
    binary = os.path.join(app, exe)
    if not os.path.isfile(binary):
        die("không thấy binary: %s" % binary)
    info("binary: %s" % exe)

    # ── 1. dọn extension ────────────────────────────────────────────────
    if not args.keep_extensions:
        for sub in ("PlugIns", "Watch"):
            p = os.path.join(app, sub)
            if os.path.isdir(p):
                shutil.rmtree(p, ignore_errors=True)
                ok("xoá %s/" % sub)

    # ── 2. đổi danh tính trong Info.plist ───────────────────────────────
    pl["CFBundleIdentifier"] = args.bundle_id
    pl["CFBundleDisplayName"] = args.name
    save_plist(pl, plist_path)
    ok("CFBundleIdentifier = %s" % args.bundle_id)
    ok("CFBundleDisplayName = %s" % args.name)

    # ── 3. bóc chữ ký cũ ────────────────────────────────────────────────
    removed = 0
    for root, dirs, files in os.walk(app):
        if "_CodeSignature" in dirs:
            shutil.rmtree(os.path.join(root, "_CodeSignature"), ignore_errors=True)
            dirs.remove("_CodeSignature")
            removed += 1
        if "embedded.mobileprovision" in files:
            os.remove(os.path.join(root, "embedded.mobileprovision"))
            removed += 1
    ok("bóc chữ ký cũ: %d mục" % removed)

    # ── 4. nhúng dylib ──────────────────────────────────────────────────
    if args.dylib:
        if not os.path.isfile(args.dylib):
            die("không thấy dylib: %s" % args.dylib)

        fw = os.path.join(app, "Frameworks")
        os.makedirs(fw, exist_ok=True)
        dst = os.path.join(fw, os.path.basename(args.dylib))
        shutil.copy2(args.dylib, dst)
        ok("copy dylib -> %s" % os.path.relpath(dst, app))

        if has_dylib(binary, os.path.basename(args.dylib)):
            ok("LC_LOAD_DYLIB đã có sẵn, bỏ qua insert")
        else:
            if not args.insert_dylib or not os.path.isfile(args.insert_dylib):
                die("cần --insert-dylib (hoặc dùng TrollFools inject sau khi cài)")
            run([args.insert_dylib,
                 "--strip-codesig", "--inplace", "--all-yes",
                 "@executable_path/Frameworks/" + os.path.basename(args.dylib),
                 binary])
            ok("chèn LC_LOAD_DYLIB")

        if not has_dylib(binary, os.path.basename(args.dylib)):
            die("otool không thấy dylib trong binary — insert thất bại")

    # ── 5. entitlements ─────────────────────────────────────────────────
    ldid = args.ldid or (shutil.which("ldid") or "")
    if not ldid or not os.path.isfile(ldid):
        die("cần --ldid (trên macOS: brew install ldid)")
    args.ldid = ldid

    tmpdir = tempfile.mkdtemp(prefix="grabclone-")
    ent_final = os.path.join(tmpdir, "final.entitlements")

    if args.ent_source == "original":
        raw = subprocess.run([args.ldid, "-e", binary],
                             capture_output=True, text=True)
        if raw.returncode != 0 or "<?xml" not in raw.stdout:
            warn("không dump được entitlements gốc — quay về template clone")
            args.ent_source = "clone"
        else:
            with open(ent_final, "w", encoding="utf-8") as f:
                f.write(raw.stdout)
            ok("entitlements: GIỮ NGUYÊN bản gốc")

    if args.ent_source == "min":
        with open(ent_final, "w", encoding="utf-8") as f:
            f.write('<?xml version="1.0" encoding="UTF-8"?>\n'
                    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
                    '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
                    '<plist version="1.0"><dict/></plist>\n')
        ok("entitlements: rỗng (chỉ để test)")

    if args.ent_source == "clone":
        if not os.path.isfile(args.ent_template):
            die("không thấy template: %s" % args.ent_template)
        txt = open(args.ent_template, encoding="utf-8").read()

        if args.isolate_app_id:
            app_id = "%s.%s" % (args.team, args.bundle_id)
        else:
            app_id = args.orig_app_id
            if not app_id.startswith(args.team + "."):
                app_id = "%s.%s" % (args.team, app_id)
        txt = (txt.replace("__TEAM__", args.team)
                  .replace("__BUNDLE__", args.bundle_id)
                  .replace("__APP_ID__", app_id))
        with open(ent_final, "w", encoding="utf-8") as f:
            f.write(txt)

        left = [ln for ln in txt.splitlines() if "__" in ln and "DOCTYPE" not in ln]
        if left:
            die("còn placeholder chưa thay: %s" % left)
        ok("entitlements: template (application-identifier = %s)" % app_id)

    # ── 6. ký: con trước, binary chính sau ──────────────────────────────
    signed = 0
    for root, _dirs, files in os.walk(app):
        for fn in files:
            p = os.path.join(root, fn)
            if p == binary or not is_macho(p):
                continue
            run([args.ldid, "-S", p])
            signed += 1
    ok("ký ldid: %d file con" % signed)

    run([args.ldid, "-S" + ent_final, binary])
    ok("ký ldid: binary chính + entitlements")

    # ── 7. verify ───────────────────────────────────────────────────────
    ent_now = subprocess.run([args.ldid, "-e", binary],
                             capture_output=True, text=True).stdout
    if args.ent_source == "clone":
        for needle in ("application-identifier", "keychain-access-groups"):
            if needle not in ent_now:
                die("entitlements sau khi ký thiếu %s" % needle)

    pl2 = load_plist(plist_path)
    if pl2.get("CFBundleIdentifier") != args.bundle_id:
        die("Info.plist chưa đổi bundle id")

    if args.dylib and not has_dylib(binary, os.path.basename(args.dylib)):
        die("binary chưa load dylib")

    ok("verify xong")
    print("\n--- entitlements thật đã nhúng ---")
    for ln in ent_now.splitlines():
        if any(k in ln for k in ("application-identifier", "keychain", "application-groups",
                                 "<string>", "team-identifier")):
            print("   " + ln.strip())
    print("---")

    # ── 8. đóng zip ─────────────────────────────────────────────────────
    payload = args.payload
    if os.path.basename(payload.rstrip("/")) != "Payload":
        die("--payload phải trỏ tới thư mục tên Payload")

    if os.path.exists(args.out):
        os.remove(args.out)

    with zipfile.ZipFile(args.out, "w", zipfile.ZIP_DEFLATED) as z:
        for root, _dirs, files in os.walk(payload):
            for fn in files:
                p = os.path.join(root, fn)
                z.write(p, os.path.relpath(p, os.path.dirname(payload)))
    ok("IPA: %s (%.1f MB)" % (args.out, os.path.getsize(args.out) / 1e6))
    print(json.dumps({"ipa": args.out, "bundle_id": args.bundle_id}, ensure_ascii=False))


if __name__ == "__main__":
    main()
