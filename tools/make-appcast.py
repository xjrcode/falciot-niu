#!/usr/bin/env python3
"""Writes the appcast (Sparkle's update feed) for one published zip, signed with the update key.

MECHANICS.md, "Updates". The release workflow runs it on every push to main that can sign; the result is uploaded as
the release's appcast.xml, next to the zip it describes, so its signature and length are always those of the zip
published with it.

Everything in the item comes from the zip itself (the app's Info.plist and executable inside it), never from what the
caller says the zip is:
  sparkle:version             CFBundleVersion, which build-app.sh makes the marketing version (VERSION); this is
                              what Sparkle compares, so only a new version is offered, never a rebuild of one
  sparkle:shortVersionString  CFBundleShortVersionString (must equal CFBundleVersion: the scheme above)
  minimumSystemVersion        LSMinimumSystemVersion, as three numbers
  hardwareRequirements        arm64 when the executable has no Intel code
  enclosure                   the URL given, the zip's length and its EdDSA signature (sign_update)
  description                 with --changelog: the release notes of that version and the earlier ones, as HTML
                              (tools/release-notes.py), which Sparkle's update window shows; left out when the
                              CHANGELOG has no section for the version
The signature is checked against the zip's own SUPublicEDKey before anything is written, so an appcast signed with
a key the app does not carry (a wrong secret, a placeholder) is never published.

Usage:
  make-appcast.py --zip Niu-1.3.0-macos-arm64.zip --url <download URL of the zip> --link <release page>
                  --sign-tool <sign_update> --key-file <private key file, or - for standard input>
                  [--verify-tool "swift tools/update-key.swift"] [--date "<RFC 822 date>"]
                  [--changelog CHANGELOG.md] --out appcast.xml
The private key is handed to sign_update on its standard input and never printed.
"""
import argparse
import email.utils
import importlib.util
import os
import plistlib
import re
import shlex
import struct
import subprocess
import sys
import zipfile
from xml.sax.saxutils import escape, quoteattr

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
CPU_X86_64 = 0x01000007
CPU_ARM64 = 0x0100000C

# tools/release-notes.py, loaded by path: python3 -I leaves this script's folder out of the import path.
_spec = importlib.util.spec_from_file_location("release_notes", os.path.join(os.path.dirname(os.path.abspath(__file__)), "release-notes.py"))
release_notes = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(release_notes)


class AppcastError(Exception):
    pass


def read_app(zip_path):
    """(Info.plist dict, executable's CPU types) of the single .app in the zip."""
    with zipfile.ZipFile(zip_path) as z:
        names = [n for n in z.namelist() if not n.startswith("__MACOSX/")]
        plists = [n for n in names if re.fullmatch(r"[^/]+\.app/Contents/Info\.plist", n)]
        if len(plists) != 1:
            raise AppcastError(f"the zip must hold exactly one app at its top level, found {len(plists)}")
        info = plistlib.loads(z.read(plists[0]))
        app = plists[0].split("/")[0]
        exe = info.get("CFBundleExecutable", "")
        try:
            head = z.open(f"{app}/Contents/MacOS/{exe}").read(4096)
        except KeyError:
            raise AppcastError(f"the zip has no executable {app}/Contents/MacOS/{exe}")
    return info, cpu_types(head)


def cpu_types(head):
    """CPU types of a Mach-O file (thin or universal) from its first bytes."""
    if len(head) < 8:
        return set()
    magic_be = struct.unpack(">I", head[:4])[0]
    if magic_be in (0xCAFEBABE, 0xCAFEBABF):  # universal: big-endian header, then one record per slice
        count = struct.unpack(">I", head[4:8])[0]
        size = 20 if magic_be == 0xCAFEBABE else 32
        return {struct.unpack(">I", head[8 + i * size:12 + i * size])[0] for i in range(count) if 12 + i * size <= len(head)}
    if struct.unpack("<I", head[:4])[0] in (0xFEEDFACF, 0xFEEDFACE):
        return {struct.unpack("<I", head[4:8])[0]}
    return set()


def three_numbers(version):
    parts = (version.split(".") + ["0", "0"])[:3]
    if not all(p.isdigit() for p in parts):
        raise AppcastError(f"LSMinimumSystemVersion is not a version: {version!r}")
    return ".".join(parts)


def sign(zip_path, sign_tool, key):
    """(signature, length) from sign_update, the key given on its standard input."""
    cmd = shlex.split(sign_tool) + ["--ed-key-file", "-", zip_path]
    r = subprocess.run(cmd, input=key, capture_output=True)
    if r.returncode != 0:
        raise AppcastError("sign_update failed: " + r.stderr.decode("utf-8", "replace").strip())
    out = r.stdout.decode("utf-8", "replace")
    sig = re.search(r'sparkle:edSignature="([A-Za-z0-9+/=]+)"', out)
    length = re.search(r'length="(\d+)"', out)
    if not sig or not length:
        raise AppcastError("sign_update printed no signature and length")
    return sig.group(1), int(length.group(1))


def item_xml(info, cpus, url, link, signature, length, date, notes=""):
    name = info.get("CFBundleName") or info.get("CFBundleExecutable") or "App"
    version = str(info.get("CFBundleVersion", ""))
    short = str(info.get("CFBundleShortVersionString", ""))
    if not re.fullmatch(r"\d+(\.\d+){1,2}", version):
        raise AppcastError(f"CFBundleVersion must be the marketing version (like 1.2.3), not {version!r}")
    if short != version:
        raise AppcastError(f"CFBundleVersion ({version}) must equal CFBundleShortVersionString ({short}): see MECHANICS.md, Updates")
    lines = [
        "    <item>",
        f"      <title>{escape(name)} {escape(short)}</title>",
        f"      <link>{escape(link)}</link>",
        f"      <pubDate>{escape(date)}</pubDate>",
        f"      <sparkle:version>{escape(version)}</sparkle:version>",
        f"      <sparkle:shortVersionString>{escape(short)}</sparkle:shortVersionString>",
    ]
    if notes:
        lines.append(f"      <description>{release_notes.cdata(notes)}</description>")
    minimum = info.get("LSMinimumSystemVersion")
    if minimum:
        lines.append(f"      <sparkle:minimumSystemVersion>{three_numbers(str(minimum))}</sparkle:minimumSystemVersion>")
    if cpus and CPU_X86_64 not in cpus and CPU_ARM64 in cpus:
        lines.append("      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>")
    lines.append(f"      <enclosure url={quoteattr(url)} length=\"{length}\" type=\"application/octet-stream\" "
                 f"sparkle:edSignature={quoteattr(signature)}/>")
    lines.append("    </item>")
    return name, "\n".join(lines)


def appcast(zip_path, url, link, sign_tool, key, verify_tool=None, date=None, changelog=None):
    """The appcast's text. changelog: the CHANGELOG.md text whose sections become the item's release notes."""
    if not url.startswith(("https://", "http://127.0.0.1:")):
        raise AppcastError(f"the download URL must be https: {url}")
    info, cpus = read_app(zip_path)
    public = str(info.get("SUPublicEDKey", ""))
    if not re.fullmatch(r"[A-Za-z0-9+/]{43}=", public):
        raise AppcastError("the app in the zip carries no public update key (SUPublicEDKey): updates are off in it")
    signature, length = sign(zip_path, sign_tool, key)
    if length != os.path.getsize(zip_path):
        raise AppcastError(f"sign_update measured {length} bytes, the zip has {os.path.getsize(zip_path)}")
    if verify_tool:
        r = subprocess.run(shlex.split(verify_tool) + ["verify", public, zip_path, signature], capture_output=True)
        if r.returncode != 0:
            raise AppcastError("the signature does not verify with the app's own public key: the private key is not "
                               "the pair of Resources/sparkle-public-key.txt")
    version = str(info.get("CFBundleVersion", ""))
    # A version that is not one is refused by item_xml, with its own message.
    notes = release_notes.notes_html(changelog, version) if changelog and release_notes.VERSION_RE.fullmatch(version) else ""
    name, item = item_xml(info, cpus, url, link, signature, length, date or email.utils.formatdate(usegmt=True), notes)
    return "\n".join([
        '<?xml version="1.0" encoding="utf-8"?>',
        f'<rss version="2.0" xmlns:sparkle="{SPARKLE_NS}">',
        "  <channel>",
        f"    <title>{escape(name)}</title>",
        f"    <link>{escape(link)}</link>",
        item,
        "  </channel>",
        "</rss>",
        "",
    ])


def main(argv):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--zip", required=True)
    p.add_argument("--url", required=True, help="where the zip is downloaded from")
    p.add_argument("--link", required=True, help="the release's web page")
    p.add_argument("--sign-tool", required=True, help="Sparkle's sign_update")
    p.add_argument("--key-file", required=True, help="the private key file, or - to read it from standard input")
    p.add_argument("--verify-tool", help='checks the signature with the public key, e.g. "swift tools/update-key.swift"')
    p.add_argument("--date", help="pubDate (RFC 822); now when not given")
    p.add_argument("--changelog", help="CHANGELOG.md: its sections become the release notes of the update window")
    p.add_argument("--out", required=True)
    a = p.parse_args(argv)
    key = sys.stdin.buffer.read() if a.key_file == "-" else open(a.key_file, "rb").read()
    if not key.strip():
        print("make-appcast: no private key given", file=sys.stderr)
        return 1
    try:
        changelog = open(a.changelog, encoding="utf-8").read() if a.changelog else None
        text = appcast(a.zip, a.url, a.link, a.sign_tool, key, a.verify_tool, a.date, changelog)
    except (AppcastError, zipfile.BadZipFile, OSError, plistlib.InvalidFileException) as e:
        print(f"make-appcast: {e}", file=sys.stderr)
        return 1
    if changelog is not None and "<description>" not in text:
        print(f"make-appcast: {a.changelog} has no section for this version: the update window shows no notes", file=sys.stderr)
    with open(a.out, "w", encoding="utf-8") as f:
        f.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
