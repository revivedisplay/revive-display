#!/usr/bin/env python3
"""Collect every L("…") in an app's Swift sources into <Localization>/en.lproj/Localizable.strings, the English
master. Translators copy it to <lang>.lproj (es, fr, de, it, zh-Hans, pt-BR) and translate the right-hand side;
%@ is a name or text filled in. Run by the build scripts, so the English table always matches the code.
  make-strings.py <sources folder> <Localization folder> <app name>"""
import re, sys, pathlib
src, dst, name = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
keys = {}
for f in sorted(src.glob("*.swift")):
    for m in re.finditer(r'\bL\("((?:[^"\\]|\\.)*)"', f.read_text()):
        keys.setdefault(m.group(1), f.name)
out = [f'/* {name}: English master. Made by make-strings.py, do not edit by hand. %@ = a name or text filled in. */', '']
for k, f in sorted(keys.items(), key=lambda kv: (kv[1], kv[0].lower())):
    out.append(f'/* {f} */\n"{k}" = "{k}";\n')
(dst / "en.lproj").mkdir(parents=True, exist_ok=True)
(dst / "en.lproj/Localizable.strings").write_text("\n".join(out))
print(f"{name}: {len(keys)} sentences")
