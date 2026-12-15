#!/usr/bin/env python3
"""Checks tools/release-notes.py (CHANGELOG.md → the update window's HTML notes) on an invented CHANGELOG, and that
build-app.sh does not turn the notes off. No network, no keys. MECHANICS.md, "Updates".

Usage: tools/test-release-notes.py
Prints OK/FAIL lines and ends with "release notes: all passed"; exit status 1 on any failure.
"""
import importlib.util
import os
import re
import sys
import xml.etree.ElementTree as ET

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("release_notes", os.path.join(ROOT, "tools", "release-notes.py"))
rn = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rn)

CHANGELOG = """# Changelog

Invented text for the test.

## Unreleased

- Not published yet.

## 2.1.0

- **Faster lists.** Scrolling a list of 10 000 rows stays smooth.
- The `--quiet` flag & the <b>tags</b> stay text; see [the guide](https://example.org/guide?a=1&b=2).
  An indented line continues the item, *with emphasis*.
- A [bad link](javascript:alert(1)) stays text.

## 2.0.10

### Windows

- Tabs can be dragged out into a window.

A paragraph after the list, ending with ]]> on purpose.

## 2.0.9

- First item.

## 1.9
- Old notes.
"""

failures = 0


def check(ok, what):
    global failures
    print(("OK   " if ok else "FAIL ") + what)
    if not ok:
        failures += 1


def versions_in(html_text):
    return re.findall(r'<div data-sparkle-version="([^"]+)">', html_text)


def main():
    check([v for v, _ in rn.sections(CHANGELOG)] == ["2.1.0", "2.0.10", "2.0.9", "1.9"],
          "sections: the version headings, in order; '## Unreleased' and the title are not versions")

    notes = rn.notes_html(CHANGELOG, "2.1.0")
    check(versions_in(notes) == ["2.1.0", "2.0.10", "2.0.9", "1.9"], "notes of 2.1.0: every version up to it, newest first")
    check(versions_in(rn.notes_html(CHANGELOG, "2.0.10")) == ["2.0.10", "2.0.9", "1.9"],
          "notes of 2.0.10: nothing newer (2.1.0 left out), 2.0.10 above 2.0.9 (compared as numbers)")
    check(rn.notes_html(CHANGELOG, "2.0.11") == "", "a version without a section: no notes at all")
    check("Not published yet" not in notes, "the 'Unreleased' section is never published")
    check("div.sparkle-installed-version, div.sparkle-installed-version ~ div { display: none; }" in notes,
          "style: the installed version's section and every older one are hidden (Sparkle's sparkle-installed-version class)")

    check("<li><strong>Faster lists.</strong> Scrolling a list of 10 000 rows stays smooth.</li>" in notes, "bold")
    check("<code>--quiet</code>" in notes, "inline code")
    check("&amp; the &lt;b&gt;tags&lt;/b&gt; stay text" in notes, "text is HTML-escaped: & < > never become markup")
    check('<a href="https://example.org/guide?a=1&amp;b=2">the guide</a>' in notes, "an https link, its address escaped once")
    check("An indented line continues the item, <em>with emphasis</em>.</li>" in notes, "an indented line continues its item; italic")
    check("[bad link](javascript:alert(1))" in notes and '<a href="javascript' not in notes,
          "a link that is not http, https or mailto stays plain text")
    check("<h4>Windows</h4>" in notes, "### becomes a sub-heading under the version's own heading")
    check("<h3>2.0.10</h3>" in notes, "each version has its version as heading")
    check("<p>A paragraph after the list, ending with ]]&gt; on purpose.</p>" in notes, "a paragraph after a list")
    check(rn.markdown_html("- a\nnot indented") == "<ul><li>a</li></ul>\n<p>not indented</p>", "an unindented line ends the list")
    check(rn.inline("`a` and `b`") == "<code>a</code> and <code>b</code>" and rn.inline("2 * 3 * 4") == "2 * 3 * 4",
          "several code spans; lone asterisks stay text")

    # Embedded in XML as make-appcast.py does it: well-formed, and the HTML comes back unchanged.
    tricky = notes + "<p>]]></p>"
    doc = ET.fromstring(f"<item><description>{rn.cdata(tricky)}</description></item>")
    check(doc.findtext("description") == tricky, "CDATA: well-formed XML and the same text back, even with ']]>' in it")

    try:
        rn.notes_html(CHANGELOG, "2.1.0-beta")
        check(False, "a version that is not numbers is refused")
    except ValueError:
        check(True, "a version that is not numbers is refused")

    script = open(os.path.join(ROOT, "build-app.sh"), encoding="utf-8").read()
    check("<key>SUShowReleaseNotes</key>" not in script,
          "build-app.sh leaves SUShowReleaseNotes out of Info.plist: Sparkle then shows the notes when the item has some")

    print("release notes: all passed" if failures == 0 else f"release notes: {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
