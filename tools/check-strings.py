#!/usr/bin/env python3
"""Lists the interface strings used in the code that are missing from the Spanish and Catalan translations.

Keys come from:
  - L("...") anywhere under Sources/ (the app's own lookup, see Core/Paths.swift);
  - SwiftUI initialisers that take a literal and localise it themselves (Text("..."), Button("..."), Toggle("..."),
    .help("..."), prompt: Text("...") ...), in Sources/Niu/UI and Sources/Niu/App;
  - EXTRA below: keys built at run time (enum raw values and titles passed through L(variable)).

It also reports SwiftUI literals with interpolation (their key would be a format the translator never sees: use
Text(verbatim: String(format: L("... %d ..."), n)) instead), and keys in the .strings files that no code uses.

Usage: tools/check-strings.py [--unused]     exit status 1 when something is missing.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES = os.path.join(ROOT, "Sources")
SWIFTUI_DIRS = [os.path.join(SOURCES, "Niu", "UI"), os.path.join(SOURCES, "Niu", "App")]
# `item("...")` builds menu items through L() (AppDelegate.swift, DataGrid.swift); `actionLabel("...")` takes a
# LocalizedStringKey (MainView.swift). Add any new helper that takes a LocalizedStringKey to the SWIFTUI pattern.
LANGS = ["es", "ca"]

# Keys that reach L() through a variable.
EXTRA = [
    # MongoShellAssist: what each method takes and the first words, shown in the completion list
    "filter, projection", "[ stages ]", "filter", "'field', filter", "document", "[ documents ]", "filter, update",
    "filter, document", "keys, options", "'name'", "drops the collection", "'database'", "command", "drops the database",
    "{ field: 1 | -1 }", "number", "{ field: 1 }", "the database: db.orders.find()", "show dbs, show collections",
    "use <database>", "the supported commands", "the collections of this database", "the databases",
    # StructureSection (StructureSections.swift); the sidebar's Connected group (Sidebar.swift)
    "Indexes", "Triggers", "Auto-increment", "Definition", "Connected (group)",
    # PGRoleDetail.attributeTitles (RolesTab.swift)
    "Can log in (LOGIN)", "Superuser (SUPERUSER)", "Can create databases (CREATEDB)", "Can create roles (CREATEROLE)",
    "Can start replication (REPLICATION)", "Bypasses row-level security (BYPASSRLS)",
    "Inherits the privileges of its roles (INHERIT)",
    # TableTabModel.Mode, DocViewMode, CollectionSection, RedisKeyPane
    "Data", "Structure", "Tree", "JSON", "Table", "Documents", "Aggregate", "Indexes", "Info", "Value",
    # FilterOp raw values that are words (the SQL operators read the same in every language)
    "Contains", "Not contains", "Has prefix", "Has suffix", "Is empty", "Is not empty", "Raw SQL",
    # EnvTag.title
    "Local", "Development", "Testing", "Staging", "Production",
    # BullState.title
    "Waiting", "Active", "Delayed", "Prioritized", "Waiting children", "Completed", "Failed", "Paused",
    # Structure grid headers (TableTab.swift)
    "Column", "Type", "Nullable", "Default", "Primary key", "Extra", "Comment", "Name", "Columns", "Unique", "Primary",
    "Method",
    # Mongo query fields
    "Filter", "Projection", "Sort",
    # Settings tabs
    "General", "Appearance", "MCP",
    # JSON view context menu (MongoJSONView.swift passes them through L())
    "Copy", "Copy All", "Copy Document", "Copy Field Path", "Edit Document…", "Paste Documents…", "Collapse All", "Expand All",
    # Menu titles (AppDelegate passes them through L())
    "File", "Edit", "View (menu)", "Window",
]

STR = r'"((?:[^"\\\n]|\\.)*)"'
L_CALL = re.compile(r'(?<![A-Za-z0-9_])L\(\s*' + STR + r'\s*\)')
L_VAR = re.compile(r'(?<![A-Za-z0-9_])L\(\s*([^")][^)]*)\)')
SWIFTUI = re.compile(
    r'(?<![A-Za-z0-9_])(?:Text|Button|Label|Toggle|TextField|SecureField|Picker|Menu|Section|Link|LabeledContent|'
    r'DisclosureGroup|TableColumn|GroupBox|ControlGroup|item|actionLabel)\(\s*' + STR
    + r'|\.(?:help|alert|confirmationDialog|navigationTitle)\(\s*' + STR
    + r'|prompt:\s*Text\(\s*' + STR + r'\s*\)')
STRINGS_LINE = re.compile(r'^\s*' + STR + r'\s*=\s*' + STR + r'\s*;\s*$')


def swift_files(dirs):
    for d in dirs:
        for base, _, files in os.walk(d):
            for f in sorted(files):
                if f.endswith(".swift"):
                    yield os.path.join(base, f)


def strip_comments(src):
    # Line comments only (block comments are not used for strings here); keep string contents intact.
    out = []
    for line in src.split("\n"):
        i, in_str = 0, False
        while i < len(line):
            c = line[i]
            if c == "\\" and in_str:
                i += 2
                continue
            if c == '"':
                in_str = not in_str
            elif not in_str and line.startswith("//", i):
                line = line[:i]
                break
            i += 1
        out.append(line)
    return "\n".join(out)


def collect():
    keys, interpolated, dynamic = {}, [], []
    for path in swift_files([SOURCES]):
        src = strip_comments(open(path, encoding="utf-8").read())
        rel = os.path.relpath(path, ROOT)
        for m in L_CALL.finditer(src):
            k = m.group(1)
            line = src.count("\n", 0, m.start()) + 1
            if "\\(" in k:
                interpolated.append(f"{rel}:{line}: L(\"{k}\")")
            elif k:
                keys.setdefault(k, f"{rel}:{line}")
        for m in L_VAR.finditer(src):
            line = src.count("\n", 0, m.start()) + 1
            dynamic.append(f"{rel}:{line}: L({m.group(1).strip()})")
    for path in swift_files(SWIFTUI_DIRS):
        src = strip_comments(open(path, encoding="utf-8").read())
        rel = os.path.relpath(path, ROOT)
        for m in SWIFTUI.finditer(src):
            k = next(g for g in m.groups() if g is not None) if any(g is not None for g in m.groups()) else ""
            line = src.count("\n", 0, m.start()) + 1
            if "\\(" in k:
                interpolated.append(f"{rel}:{line}: {m.group(0)}")
            elif k.strip():
                keys.setdefault(k, f"{rel}:{line}")
    for k in EXTRA:
        keys.setdefault(k, "tools/check-strings.py EXTRA")
    return keys, interpolated, dynamic


def read_strings(lang):
    path = os.path.join(ROOT, "Resources", f"{lang}.lproj", "Localizable.strings")
    table, bad = {}, []
    if not os.path.exists(path):
        return None, path, bad
    in_comment = False
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        s = line.strip()
        if in_comment:
            in_comment = "*/" not in s
            continue
        if s.startswith("/*"):
            in_comment = "*/" not in s
            continue
        if not s or s.startswith("//"):
            continue
        m = STRINGS_LINE.match(line)
        if not m:
            bad.append(f"{path}:{n}: cannot read: {s}")
            continue
        if m.group(1) in table:
            bad.append(f"{path}:{n}: duplicate key: {m.group(1)}")
        table[m.group(1)] = m.group(2)
    return table, path, bad


def formats(s):
    return sorted(re.findall(r'%(?:\d+\$)?[@dfs]|%ld|%lld', s))


def main():
    show_unused = "--unused" in sys.argv
    keys, interpolated, dynamic = collect()
    problems = 0
    for lang in LANGS:
        table, path, bad = read_strings(lang)
        if table is None:
            print(f"{lang}: {path} does not exist")
            problems += 1
            continue
        missing = sorted(k for k in keys if k not in table)
        for k in missing:
            print(f"{lang}: missing \"{k}\"   ({keys[k]})")
        for k, v in table.items():
            if k in keys and formats(k) != formats(v):
                print(f"{lang}: format mismatch \"{k}\" -> \"{v}\"")
                problems += 1
        for b in bad:
            print(b)
        problems += len(missing) + len(bad)
        if show_unused:
            for k in sorted(set(table) - set(keys)):
                print(f"{lang}: unused \"{k}\"")
    for i in interpolated:
        print(f"interpolated literal (not translatable): {i}")
    problems += len(interpolated)
    if show_unused:
        for d in dynamic:
            print(f"dynamic key (make sure it is in EXTRA): {d}")
    print(f"{len(keys)} keys; {problems} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
