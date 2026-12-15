#!/usr/bin/env python3
"""Turns CHANGELOG.md into the HTML release notes of the update window (Sparkle's standard window).

MECHANICS.md, "Updates", "Release notes in the update window". tools/make-appcast.py embeds the result in the appcast
item's <description>; run on its own it prints the HTML, to look at:
  release-notes.py CHANGELOG.md 1.4.3

What it writes, for the release of version V:
  - one <div data-sparkle-version="X"> per CHANGELOG section `## X` with X <= V, newest first, each with its version
    as a heading and its text as HTML;
  - a <style> that hides the div of the version installed and every div after it. Sparkle (2.5 and later, HTML notes)
    adds the class `sparkle-installed-version` to the element whose data-sparkle-version equals the running copy's
    CFBundleVersion, which build-app.sh makes the version; so a copy sees the notes of every version newer than its
    own. A copy whose version has no section (older than the CHANGELOG) sees them all.
  - nothing when V has no section: the window then shows no notes rather than only older ones.
Sections whose heading is not a version (`## Unreleased`) and sections newer than V are left out.

Markdown understood (what the CHANGELOG uses): `###` headings, `-`/`*` lists (an indented line continues its item),
paragraphs, `code`, **bold**, *italic*, [links](https://…) (http, https and mailto only; others stay text). Every
piece of text is HTML-escaped. Standard library only (the release runner's python3).
"""
import html
import re
import sys

VERSION_RE = re.compile(r"\d+(\.\d+){1,2}")

# The installed version and every older one are hidden; the rest is spacing only (Sparkle sets the font and colours).
STYLE = ("<style>"
         "div.sparkle-installed-version, div.sparkle-installed-version ~ div { display: none; } "
         "h3 { margin: 0.9em 0 0.3em; } h4 { margin: 0.7em 0 0.2em; } "
         "ul { margin: 0.2em 0; padding-left: 1.3em; } li { margin: 0.25em 0; } p { margin: 0.4em 0; }"
         "</style>")


def version_key(v):
    return tuple(int(p) for p in (v.split(".") + ["0", "0"])[:3])


def sections(text):
    """[(version, markdown body)] of the `## <version>` sections, in the file's order."""
    out = []
    current = None
    for line in text.splitlines():
        if line.startswith("## "):
            words = line[3:].split()
            name = words[0] if words else ""
            current = [name, []] if VERSION_RE.fullmatch(name) else None
            if current:
                out.append(current)
        elif line.startswith("# "):
            current = None
        elif current is not None:
            current[1].append(line)
    return [(v, "\n".join(body).strip("\n")) for v, body in out]


def _span(text):
    """Inline markdown of text with no code spans: escaped, then links, bold and italic."""
    t = html.escape(text, quote=True)

    def link(m):
        url = html.unescape(m.group(2))
        if not re.match(r"(https?:|mailto:)", url, re.I):
            return m.group(0)
        return f'<a href="{html.escape(url, quote=True)}">{m.group(1)}</a>'

    t = re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", link, t)
    t = re.sub(r"\*\*(?=\S)(.+?)(?<=\S)\*\*", r"<strong>\1</strong>", t)
    t = re.sub(r"(?<![\w*])\*(?=[^\s*])(.+?)(?<=[^\s*])\*(?![\w*])", r"<em>\1</em>", t)
    return t


def inline(text):
    """Inline markdown to HTML: `code` spans are kept verbatim (escaped), the rest goes through _span."""
    parts = re.split(r"(`[^`]+`)", text)
    return "".join(f"<code>{html.escape(p[1:-1], quote=True)}</code>" if p.startswith("`") and p.endswith("`") and len(p) > 1
                   else _span(p) for p in parts)


def markdown_html(md):
    """Block markdown to HTML: headings (### → h4, deeper → h5), lists, paragraphs."""
    out = []
    items = None       # the open list's items, each a list of lines
    para = None        # the open paragraph's lines

    def close():
        nonlocal items, para
        if items is not None:
            out.append("<ul>" + "".join(f"<li>{inline(' '.join(i))}</li>" for i in items) + "</ul>")
            items = None
        if para is not None:
            out.append(f"<p>{inline(' '.join(para))}</p>")
            para = None

    for raw in md.splitlines():
        line = raw.rstrip()
        stripped = line.strip()
        heading = re.match(r"(#{3,6})\s+(.*)", stripped)
        item = re.match(r"[-*+]\s+(.*)", line)
        if not stripped:
            close()
        elif heading and not raw.startswith(" "):
            close()
            tag = "h4" if len(heading.group(1)) == 3 else "h5"
            out.append(f"<{tag}>{inline(heading.group(2).strip())}</{tag}>")
        elif item:
            if para is not None:
                close()
            if items is None:
                items = []
            items.append([item.group(1).strip()])
        elif items is not None and raw[:1] in (" ", "\t"):
            items[-1].append(stripped)
        else:
            if items is not None:
                close()
            para = (para or []) + [stripped]
    close()
    return "\n".join(out)


def notes_html(changelog_text, version):
    """The release notes of `version` (HTML), or "" when the CHANGELOG has no section for it."""
    if not VERSION_RE.fullmatch(version):
        raise ValueError(f"not a version: {version!r}")
    found = sections(changelog_text)
    if version not in (v for v, _ in found):
        return ""
    chosen = [(v, body) for v, body in found if version_key(v) <= version_key(version)]
    chosen.sort(key=lambda s: version_key(s[0]), reverse=True)
    divs = [f'<div data-sparkle-version="{html.escape(v, quote=True)}">\n<h3>{html.escape(v)}</h3>\n{markdown_html(body)}\n</div>'
            for v, body in chosen]
    return STYLE + "\n" + "\n".join(divs)


def cdata(text):
    """text inside a CDATA section; a "]]>" in it is split across two sections."""
    return "<![CDATA[" + text.replace("]]>", "]]]]><![CDATA[>") + "]]>"


def main(argv):
    if len(argv) != 2:
        print("usage: release-notes.py CHANGELOG.md <version>", file=sys.stderr)
        return 2
    with open(argv[0], encoding="utf-8") as f:
        out = notes_html(f.read(), argv[1])
    if not out:
        print(f"release-notes: no section for {argv[1]} in {argv[0]}", file=sys.stderr)
        return 1
    print(out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
