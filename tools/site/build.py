#!/usr/bin/env python3
"""The website in Catalan and Spanish, made from the English page.

  tools/site/build.py            writes docs/ca/index.html, docs/es/index.html and docs/sitemap.xml
  tools/site/build.py --check    writes nothing; fails when a text has no translation or a page is out of date
  tools/site/build.py --missing  prints the English texts without a translation, one JSON string per line

docs/index.html is the only page edited by hand. Its texts are the keys of ca.json and es.json beside this script:
change one there and this script says which translation it needs.
"""
import html, json, re, sys
from html.parser import HTMLParser
from pathlib import Path

HERE = Path(__file__).resolve().parent
DOCS = HERE.parent.parent / "docs"
SITE = "https://xjrcode.github.io/falciot-niu/"
LANGS = ["ca", "es"]
INLINE = {"a", "b", "br", "code", "em", "i", "span", "strong"}
VOID = {"br", "img", "link", "meta", "input", "hr", "source"}
SKIP = {"script", "style", "pre", "svg", "code"}
ATTRS = ("alt", "aria-label", "title", "data-light", "data-dark", "data-enlarge")
META = {"description", "og:title", "og:description", "og:image:alt", "twitter:title", "twitter:description", "twitter:image:alt"}


class Texts(HTMLParser):
    """Every text to translate, as (start, end) in the page: the inside of the smallest element that holds a whole
    sentence (links and bold included), and the attributes a person reads."""

    def __init__(self, page):
        super().__init__(convert_charrefs=False)
        self.page, self.found, self.stack = page, [], []
        self.lines = [0]
        for line in page.splitlines(keepends=True):
            self.lines.append(self.lines[-1] + len(line))
        self.feed(page)

    def here(self):
        line, column = self.getpos()
        return self.lines[line - 1] + column

    def handle_starttag(self, tag, attrs):
        raw, at = self.get_starttag_text(), self.here()
        hidden = any(p["skip"] for p in self.stack)
        for name, value in attrs:
            if hidden or not value or not (name in ATTRS or (tag == "meta" and name == "content" and
                                                   (dict(attrs).get("name") or dict(attrs).get("property")) in META)):
                continue
            m = re.search(r'\s%s="([^"]*)"' % re.escape(name), raw)
            self.found.append((at + m.start(1), at + m.end(1)))
        if tag in VOID:
            return
        for parent in self.stack:
            parent["inline"] = parent["inline"] and tag in INLINE
        self.stack.append({"tag": tag, "from": at + len(raw), "text": False, "inline": True, "n": len(self.found),
                           "skip": tag in SKIP or dict(attrs).get("translate") == "no"})

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        if tag not in VOID:
            self.handle_endtag(tag)

    def handle_data(self, data):
        if self.stack and re.search(r"[^\W\d_]", data):
            self.stack[-1]["text"] = True

    def handle_endtag(self, tag):
        e = self.stack.pop()
        assert e["tag"] == tag, f"line {self.getpos()[0]}: </{tag}> closes <{e['tag']}>"
        if e["text"] and e["inline"] and not e["skip"] and not any(p["skip"] for p in self.stack):
            # A sentence swallows the bits found inside it.
            self.found[e["n"]:] = [(e["from"], self.here())]


def questions(node, turn):
    """The texts of a JSON-LD block a search engine shows."""
    if isinstance(node, dict):
        return {k: (turn(v) if k in ("description", "text") or (k == "name" and node.get("@type") == "Question")
                    else v if isinstance(v, str) else questions(v, turn)) for k, v in node.items()}
    if isinstance(node, list):
        return [questions(v, turn) for v in node]
    return node


def translate(page, turn, plain, lang):
    out, last = [], 0
    for start, end in sorted(Texts(page).found):
        text = page[start:end]
        inner = text.strip()
        a = text.index(inner)
        out += [page[last:start], text[:a], turn(inner), text[a + len(inner):]]
        last = end
    page = "".join(out) + page[last:]
    page = re.sub(r'(<script type="application/ld\+json">)(.*?)(</script>)',
                  lambda m: m[1] + json.dumps(questions(json.loads(m[2]), plain), ensure_ascii=False) + m[3], page, flags=re.S)
    page = page.replace('<html lang="en">', f'<html lang="{lang}">', 1)
    page = page.replace(f'<link rel="canonical" href="{SITE}">', f'<link rel="canonical" href="{SITE}{lang}/">', 1)
    page = page.replace(f'<meta property="og:url" content="{SITE}">', f'<meta property="og:url" content="{SITE}{lang}/">', 1)
    page = re.sub(r'(src|href|poster)="(img|video)/', r'\1="../\2/', page)
    where = {l: "./" if l == lang else "../" if l == "en" else f"../{l}/" for l in ["en", *LANGS]}
    page = re.sub(r'<a href="[^"]*" (hreflang="(\w+)" lang="\w+" title="[^"]*")(?: aria-current="page")?>',
                  lambda m: f'<a href="{where[m[2]]}" {m[1]}{" aria-current=" + chr(34) + "page" + chr(34) if m[2] == lang else ""}>', page)
    page = re.sub(r'(video/[a-z-]+)-en\.', rf'\1-{lang}.', page)
    return page


def main():
    page = (DOCS / "index.html").read_text()
    missing, wrong, files = {}, [], {}
    for lang in LANGS:
        path = HERE / f"{lang}.json"
        words, used = json.loads(path.read_text()) if path.exists() else {}, set()

        # Search engines read the FAQ without its tags and entities, and a picture's name repeats its caption.
        bare = lambda t: html.unescape(re.sub(r"<[^>]+>", "", t))
        plains = {bare(k): bare(v) for k, v in words.items()}

        def plain(text):
            return plains[text] if text in plains else turn(text)

        def turn(text):
            if text.startswith("Niu: "):
                return "Niu: " + turn(text[5:])
            used.add(text)
            if text not in words:
                missing.setdefault(text, []).append(lang)
                return text
            return words[text]
        files[DOCS / lang / "index.html"] = translate(page, turn, plain, lang)
        wrong += [f"{lang}.json: no longer on the page: {k[:80]}" for k in words if k not in used]
        tags = lambda t: sorted(re.findall(r"<[^>]+>", t))
        wrong += [f"{lang}.json: other tags than the English: {k[:80]}" for k in used & words.keys() if tags(k) != tags(words[k])]
    if "--missing" in sys.argv:
        for text in missing:
            print(json.dumps(text, ensure_ascii=False))
        return 0
    alternates = "".join(f'\n    <xhtml:link rel="alternate" hreflang="{l}" href="{SITE}{p}"/>'
                         for l, p in [("en", ""), ("ca", "ca/"), ("es", "es/"), ("x-default", "")])
    files[DOCS / "sitemap.xml"] = ('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" '
                                   'xmlns:xhtml="http://www.w3.org/1999/xhtml">\n'
                                   + "".join(f"  <url>\n    <loc>{SITE}{p}</loc>{alternates}\n  </url>\n" for p in ["", "ca/", "es/"]) + "</urlset>\n")
    wrong += [f"no translation in {', '.join(l)}: {t[:100]}" for t, l in missing.items()]
    if "--check" in sys.argv:
        wrong += [f"{f.relative_to(DOCS)} is out of date: run tools/site/build.py" for f, t in files.items()
                  if not f.exists() or f.read_text() != t]
    elif not wrong:
        for f, t in files.items():
            f.parent.mkdir(exist_ok=True)
            f.write_text(t)
            print(f"wrote docs/{f.relative_to(DOCS)}")
    print("\n".join(wrong) if wrong else "the website's texts are all translated", file=sys.stderr if wrong else sys.stdout)
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
