#!/usr/bin/env python3
"""List image sets in the asset catalogs that no source file appears to reference.

Usage: python3 scripts/find-unused-images.py [--json]
Read-only. A name counts as used when it appears as a string literal anywhere in
Swift/plist/storyboard/xib/json sources, or as a generated asset symbol (Image(.name)).
Names built at runtime (string interpolation) can't be detected, so review the list
before deleting anything."""
import json, re, sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
sets = {}
for imageset in root.rglob("*.imageset"):
    if ".git" in imageset.parts or "Packages" in imageset.parts:
        continue
    size = sum(f.stat().st_size for f in imageset.iterdir() if f.is_file())
    sets[imageset.stem] = (imageset.relative_to(root), size)

text = []
for pattern in ("*.swift", "*.plist", "*.storyboard", "*.xib", "*.json", "*.strings"):
    for path in root.rglob(pattern):
        if ".git" in path.parts or path.suffix == ".json" and ".imageset" in str(path):
            continue
        try:
            text.append(path.read_text(errors="ignore"))
        except OSError:
            pass
corpus = "\n".join(text)

def symbol(name):
    parts = re.split(r"[-_ ]+", name)
    return parts[0][:1].lower() + parts[0][1:] + "".join(p[:1].upper() + p[1:] for p in parts[1:])

unused = [(name, path, size) for name, (path, size) in sorted(sets.items())
          if f'"{name}"' not in corpus and not re.search(r"\.\s*" + re.escape(symbol(name)) + r"\b", corpus)]
if "--json" in sys.argv:
    print(json.dumps([{"name": n, "path": str(p), "bytes": s} for n, p, s in unused], indent=2))
else:
    for name, path, size in unused:
        print(f"{size/1024:8.0f} KB  {path}")
    print(f"{len(unused)} of {len(sets)} image sets look unused, {sum(s for *_, s in unused)/1_048_576:.1f} MB total.")
