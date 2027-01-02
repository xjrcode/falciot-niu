#!/usr/bin/env python3
"""Checks tools/make-appcast.py against sample zips, with Sparkle's real sign_update and throwaway keys made in a
temporary folder (tools/update-key.swift; never the Keychain). No network. MECHANICS.md, "Updates".

Usage: tools/test-appcast.py [path to sign_update]   (default: the one in .build/artifacts, after swift build)
Prints OK/FAIL lines and ends with "appcast: all passed"; exit status 1 on any failure.
"""
import glob
import os
import plistlib
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import importlib.util  # noqa: E402

spec = importlib.util.spec_from_file_location("make_appcast", os.path.join(ROOT, "tools", "make-appcast.py"))
make_appcast = importlib.util.module_from_spec(spec)
spec.loader.exec_module(make_appcast)

NS = {"sparkle": make_appcast.SPARKLE_NS}
KEYTOOL = "swift " + os.path.join(ROOT, "tools", "update-key.swift")
failures = 0


def check(ok, what):
    global failures
    print(("OK   " if ok else "FAIL ") + what)
    if not ok:
        failures += 1


def new_key(folder, name):
    path = os.path.join(folder, name)
    public = subprocess.run(KEYTOOL.split() + ["new", path], capture_output=True, text=True, check=True).stdout.strip()
    return path, public


def macho(cpus):
    if len(cpus) == 1:
        return struct.pack("<II", 0xFEEDFACF, cpus[0]) + b"\0" * 64
    head = struct.pack(">II", 0xCAFEBABE, len(cpus))
    for c in cpus:
        head += struct.pack(">IIIII", c, 0, 0, 0, 0)
    return head + b"\0" * 64


def sample_zip(folder, name, info, cpus=(make_appcast.CPU_ARM64,), extra=b""):
    path = os.path.join(folder, name)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("Sample.app/Contents/Info.plist", plistlib.dumps(info))
        z.writestr("Sample.app/Contents/MacOS/Sample", macho(list(cpus)) + extra)
        z.writestr("__MACOSX/Sample.app/._Info.plist", b"resource fork")
    return path


def info(version, short=None, key="", build="7"):
    d = {"CFBundleName": "Sample", "CFBundleExecutable": "Sample", "CFBundleShortVersionString": short or version,
         "CFBundleVersion": version, "SampleBuildNumber": build, "LSMinimumSystemVersion": "26.0"}
    if key:
        d["SUPublicEDKey"] = key
    return d


def run(zip_path, key_file, sign_tool, url="https://github.com/o/r/releases/download/v1.3.0/Sample-1.3.0.zip"):
    key = open(key_file, "rb").read()
    return make_appcast.appcast(zip_path, url, "https://github.com/o/r/releases/tag/v1.3.0", sign_tool, key, KEYTOOL,
                                "Sun, 13 Dec 2026 10:00:00 GMT")


def fails(fn, needle):
    try:
        fn()
    except make_appcast.AppcastError as e:
        return needle in str(e)
    return False


def main():
    sign_tool = sys.argv[1] if len(sys.argv) > 1 else next(iter(sorted(glob.glob(os.path.join(ROOT, ".build/artifacts/**/bin/sign_update"), recursive=True))), "")
    if not os.path.isfile(sign_tool):
        print("FAIL sign_update not found (run swift build first, or pass its path)")
        return 1
    with tempfile.TemporaryDirectory(prefix="appcast-test-") as tmp:
        key1, pub1 = new_key(tmp, "key1")
        key2, pub2 = new_key(tmp, "key2")
        check(os.stat(key1).st_mode & 0o777 == 0o600 and len(pub1) == 44 and pub1 != pub2, "keys: made in files, mode 0600, two different ones")

        z = sample_zip(tmp, "Sample-1.3.0.zip", info("1.3.0", key=pub1))
        xml = run(z, key1, sign_tool)
        root = ET.fromstring(xml)
        items = root.findall("./channel/item")
        item = items[0] if items else None
        enc = item.find("enclosure") if item is not None else None
        check(len(items) == 1, "appcast: one item")
        check(item is not None and item.findtext("sparkle:version", namespaces=NS) == "1.3.0"
              and item.findtext("sparkle:shortVersionString", namespaces=NS) == "1.3.0",
              "appcast: sparkle:version and shortVersionString are the marketing version, not the build number")
        check(item is not None and item.findtext("sparkle:minimumSystemVersion", namespaces=NS) == "26.0.0"
              and item.findtext("sparkle:hardwareRequirements", namespaces=NS) == "arm64",
              "appcast: macOS 26.0.0 and arm64 required, from the zip's Info.plist and executable")
        sig = enc.get(f"{{{make_appcast.SPARKLE_NS}}}edSignature") if enc is not None else ""
        check(enc is not None and enc.get("url") == "https://github.com/o/r/releases/download/v1.3.0/Sample-1.3.0.zip"
              and enc.get("length") == str(os.path.getsize(z)) and enc.get("type") == "application/octet-stream",
              "appcast: the enclosure is the zip's URL and its exact length")
        ok = subprocess.run(KEYTOOL.split() + ["verify", pub1, z, sig], capture_output=True).returncode == 0
        check(ok, "appcast: the enclosure's signature verifies with the app's public key")
        check(subprocess.run(KEYTOOL.split() + ["verify", pub2, z, sig], capture_output=True).returncode != 0,
              "appcast: and not with another key")

        # The same version rebuilt (another build number, other bytes): same sparkle:version, new length and signature.
        z2 = sample_zip(tmp, "Sample-1.3.0-rebuilt.zip", info("1.3.0", key=pub1, build="8"), extra=b"rebuilt")
        root2 = ET.fromstring(run(z2, key1, sign_tool))
        item2 = root2.find("./channel/item")
        enc2 = item2.find("enclosure")
        check(item2.findtext("sparkle:version", namespaces=NS) == "1.3.0" and enc2.get("length") == str(os.path.getsize(z2))
              and enc2.get(f"{{{make_appcast.SPARKLE_NS}}}edSignature") != sig,
              "appcast: a rebuild of 1.3.0 keeps sparkle:version 1.3.0 with the new zip's length and signature")

        universal = sample_zip(tmp, "u.zip", info("1.3.0", key=pub1), cpus=(make_appcast.CPU_X86_64, make_appcast.CPU_ARM64))
        check(ET.fromstring(run(universal, key1, sign_tool)).find("./channel/item/sparkle:hardwareRequirements", NS) is None,
              "appcast: a universal executable requires no architecture")
        intel = sample_zip(tmp, "i.zip", info("1.3.0", key=pub1), cpus=(make_appcast.CPU_X86_64,))
        check(ET.fromstring(run(intel, key1, sign_tool)).find("./channel/item/sparkle:hardwareRequirements", NS) is None,
              "appcast: nor does an Intel one (Sparkle has no such value; it has a feed of its own)")

        check(fails(lambda: run(z, key2, sign_tool), "does not verify with the app's own public key"),
              "refused: signed with a private key that is not the app's pair")
        placeholder = sample_zip(tmp, "p.zip", info("1.3.0", key="PLACEHOLDER-not-a-key"))
        check(fails(lambda: run(placeholder, key1, sign_tool), "no public update key"), "refused: an app built without a key (placeholder)")
        build_version = sample_zip(tmp, "b.zip", info("57", short="1.3.0", key=pub1))
        check(fails(lambda: run(build_version, key1, sign_tool), "must be the marketing version")
              or fails(lambda: run(build_version, key1, sign_tool), "must equal"),
              "refused: CFBundleVersion is a build number, not the version")
        mismatch = sample_zip(tmp, "m.zip", info("1.3.0", short="1.3.1", key=pub1))
        check(fails(lambda: run(mismatch, key1, sign_tool), "must equal"), "refused: CFBundleVersion differs from the version shown")
        check(fails(lambda: run(z, key1, sign_tool, url="http://example.com/x.zip"), "must be https"), "refused: a download URL that is not https")
        two = os.path.join(tmp, "two.zip")
        with zipfile.ZipFile(two, "w") as zz:
            zz.writestr("A.app/Contents/Info.plist", plistlib.dumps(info("1.3.0", key=pub1)))
            zz.writestr("B.app/Contents/Info.plist", plistlib.dumps(info("1.3.0", key=pub1)))
        check(fails(lambda: run(two, key1, sign_tool), "exactly one app"), "refused: a zip with two apps")

        # Release notes from a CHANGELOG (invented text): the item's <description> holds this version and the older ones.
        changelog = "# Changelog\n\n## 1.4.0\n\n- Not out yet.\n\n## 1.3.0\n\n- **New:** `tabs` & more.\n\n## 1.2.0\n\n- Older.\n"
        key = open(key1, "rb").read()
        with_notes = make_appcast.appcast(z, "https://github.com/o/r/releases/download/v1.3.0/Sample-1.3.0.zip",
                                          "https://github.com/o/r/releases/tag/v1.3.0", sign_tool, key, KEYTOOL,
                                          "Sun, 13 Dec 2026 10:00:00 GMT", changelog)
        desc = ET.fromstring(with_notes).findtext("./channel/item/description") or ""
        check('<div data-sparkle-version="1.3.0">' in desc and '<div data-sparkle-version="1.2.0">' in desc
              and "Not out yet" not in desc and "<code>tabs</code> &amp; more" in desc,
              "appcast: with a CHANGELOG, the description is the HTML notes of 1.3.0 and older, nothing newer")
        check(ET.fromstring(xml).find("./channel/item/description") is None, "appcast: without a CHANGELOG, no description")
        no_section = make_appcast.appcast(z, "https://github.com/o/r/releases/download/v1.3.0/Sample-1.3.0.zip",
                                          "https://github.com/o/r/releases/tag/v1.3.0", sign_tool, key, KEYTOOL,
                                          "Sun, 13 Dec 2026 10:00:00 GMT", "## 1.2.0\n\n- Older.\n")
        check(ET.fromstring(no_section).find("./channel/item/description") is None,
              "appcast: a CHANGELOG without this version's section gives no description")

        # The command line: the key comes on standard input and is never printed.
        out = os.path.join(tmp, "appcast.xml")
        r = subprocess.run([sys.executable, "-I", os.path.join(ROOT, "tools", "make-appcast.py"), "--zip", z,
                            "--url", "https://github.com/o/r/releases/download/v1.3.0/Sample-1.3.0.zip",
                            "--link", "https://github.com/o/r/releases/tag/v1.3.0", "--sign-tool", sign_tool,
                            "--key-file", "-", "--verify-tool", KEYTOOL, "--out", out],
                           input=open(key1, "rb").read(), capture_output=True)
        secret = open(key1).read().strip()
        check(r.returncode == 0 and os.path.isfile(out) and secret not in (r.stdout + r.stderr).decode() and secret not in open(out).read(),
              "command line: key on standard input, appcast written, the key in no output")
        r = subprocess.run([sys.executable, "-I", os.path.join(ROOT, "tools", "make-appcast.py"), "--zip", z, "--url", "https://x/y.zip",
                            "--link", "https://x", "--sign-tool", sign_tool, "--key-file", "-", "--out", out + ".2"],
                           input=b"", capture_output=True)
        check(r.returncode != 0 and not os.path.exists(out + ".2"), "command line: no key, no appcast")
        cl = os.path.join(tmp, "CHANGELOG.md")
        with open(cl, "w", encoding="utf-8") as f:
            f.write(changelog)
        r = subprocess.run([sys.executable, "-I", os.path.join(ROOT, "tools", "make-appcast.py"), "--zip", z,
                            "--url", "https://github.com/o/r/releases/download/v1.3.0/Sample-1.3.0.zip",
                            "--link", "https://github.com/o/r/releases/tag/v1.3.0", "--sign-tool", sign_tool,
                            "--key-file", "-", "--changelog", cl, "--out", out + ".3"],
                           input=open(key1, "rb").read(), capture_output=True)
        check(r.returncode == 0 and "data-sparkle-version" in (ET.parse(out + ".3").findtext("./channel/item/description") or ""),
              "command line: --changelog puts the notes in the appcast written")
    print("appcast: all passed" if failures == 0 else f"appcast: {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
