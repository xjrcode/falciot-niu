#!/usr/bin/env python3
"""Every sheet and popover goes through appSheet / appPopover (UI/Appearance.swift), which give its content the app's
tint and push-button style: presented with .sheet or .popover directly, its buttons come out as the system's, dim
grey in dark mode. Prints each direct use and exits 1 if there is one."""
import pathlib, re, sys
root = pathlib.Path(__file__).resolve().parent.parent / "Sources" / "Niu"
bad = []
for f in sorted(root.rglob("*.swift")):
    if f.name == "Appearance.swift":
        continue
    for n, line in enumerate(f.read_text().splitlines(), 1):
        code = line.split("//")[0]
        if re.search(r"\.(sheet|popover)\(", code):
            bad.append(f"{f.relative_to(root.parent.parent)}:{n}: {line.strip()}")
for b in bad:
    print("chrome: use appSheet/appPopover:", b)
print(f"chrome: {len(bad)} problem(s)")
sys.exit(1 if bad else 0)
