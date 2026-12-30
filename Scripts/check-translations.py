#!/usr/bin/env python3
"""Checks that every interface text has an English and Spanish translation, and that none is left over."""
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parent.parent / "OmniVideo"
string = r'"((?:[^"\\]|\\.)*)"'
table = {}
for key, en, es in re.findall(rf"^    {string}: Translation\(en: {string}, es: {string}\),$", (root / "Support/Translations.swift").read_text(), re.M):
    table[key] = (en, es)
used = {k for f in root.rglob("*.swift") for k in re.findall(rf"\bL\({string}", f.read_text())}
arguments = lambda s: re.findall(r"%[d@]", s)
problems = [f"not translated: {k}" for k in sorted(used - table.keys())]
problems += [f"unused: {k}" for k in sorted(table.keys() - used)]
problems += [f"different placeholders: {k}" for k, v in table.items() if any(arguments(k) != arguments(t) for t in v)]
print("\n".join(problems) or f"{len(used)} texts, all translated")
sys.exit(bool(problems))
