#!/usr/bin/env python3
"""Check translations against the English master: every sentence translated, nothing extra, the same %@
placeholders, and the file valid.   check-strings.py <Localization folder> [lang …]"""
import sys, pathlib, plistlib, subprocess
loc = pathlib.Path(sys.argv[1])
en = plistlib.loads(subprocess.run(["plutil", "-convert", "xml1", "-o", "-", str(loc / "en.lproj/Localizable.strings")], capture_output=True, check=True).stdout)
langs = sys.argv[2:] or sorted(p.stem for p in loc.glob("*.lproj") if p.stem != "en")
bad = 0
for lang in langs:
    f = loc / f"{lang}.lproj/Localizable.strings"
    r = subprocess.run(["plutil", "-convert", "xml1", "-o", "-", str(f)], capture_output=True)
    if r.returncode: print(f"{lang}: NOT VALID: {r.stderr.decode().strip()}"); bad += 1; continue
    t = plistlib.loads(r.stdout)
    missing = [k for k in en if k not in t]; extra = [k for k in t if k not in en]
    ph = [k for k in en if k in t and t[k].count("%@") != k.count("%@")]
    same = [k for k in en if t.get(k) == k and len(k) > 12]
    for name, lst in (("missing", missing), ("not in English", extra), ("placeholder count differs", ph)):
        for k in lst: print(f"{lang}: {name}: {k[:80]}"); bad += 1
    print(f"{lang}: {len(t)}/{len(en)} sentences" + (f", {len(same)} left in English (check)" if same else ""))
sys.exit(1 if bad else 0)
