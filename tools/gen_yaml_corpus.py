#!/usr/bin/env python3
"""Generate src/yaml_corpus.zig: differential test fixtures for the YAML
parser, with expected output computed by PyYAML + json.dumps (the exact
pipeline ansible-doc uses).

Usage: python3.12 tools/gen_yaml_corpus.py [collections_root]

The collections root should contain ansible_collections/<ns>/<coll>/; when
present, DOCUMENTATION/RETURN strings from real collection plugins are added
to the corpus. Expected values are rendered with json.dumps(sort_keys=True,
indent=4) so the Zig side compares byte-for-byte.
"""

from __future__ import annotations

import ast
import datetime
import json
import sys
from pathlib import Path

import yaml

SYNTHETIC = [
    "",
    "# only comment\n",
    "---\n",
    "---\n...\n",
    "--- foo",
    "k: v",
    "k: 1",
    "k: yes",
    "k: no",
    "k: on",
    "k: off",
    "k: y",
    "k: n",
    "k: 2.10",
    "k: 1e3",
    "k: 1.5e+3",
    "k: 1.5E+3",
    "k: .5",
    "k: 5.",
    "k: .inf",
    "k: -.inf",
    "k: .nan",
    "k: 0x1f",
    "k: 0xdead_beef",
    "k: 010",
    "k: 0o17",
    "k: 0b101",
    "k: 1_000",
    "k: 1__0",
    "k: 1:30",
    "k: 1:30:45",
    "k: -5",
    "k: +5",
    "k: 2001-12-14",
    "k: 2001-12-14t21:59:43.10-05:00",
    "k: ~",
    "k:",
    "k:\n",
    "k:\nj: 1",
    "k: null",
    "k: NULL",
    "k: v # comment",
    "k: v# not comment",
    "k: a#b",
    "k:   v",
    "text\nmore",
    "text\n  more",
    "text\n\nmore",
    "k: plain\n  cont\n  more\nj: 1",
    "k: plain\n\n  blank\nj: 1",
    "a: 1\nb:\n  c: 2\n  d:\n  - e\n  - f: g\nz: 3",
    "a:\n- 1\n- 2",
    "a:\n  - 1\n- 2",  # error
    "- - a\n- b",
    "- k: v\n  j: w",
    "k: |\n  line1\n  line2\nother: 1",
    "k: |-\n  a\n\n\n",
    "k: |+\n  a\n\n",
    "k: |2\n   a\n",
    "k: >-\n  fold\n  me\n\n  para2\nother: 1",
    "k: >\n  a\n   b\n  c\n",
    "k: 'quo''ted'",
    'k: "tab\\there"',
    "k: 'multi\n  line'",
    'k: "first\n  second"',
    'k: "esc \\u00e9 \\x41 \\n \\\\ \\\" \\/"',
    'k: "cont\\\n  inue"',
    "k: [1, {a: b}, 'x']",
    "k: {a: b,\n c: d}",
    "k: [a, b,]",
    "k: {a}",
    "k: {a, b: 1}",
    "k: [a, b, c:\n  d]",
    "k: [1, [2, [3]]]",
    "k: [a: b, c: d]",
    "k: [foo: bar]",
    "k: !!str 5",
    "k: !!str",
    "a: &x {p: 1}\nb: *x",
    "m: &base {a: 1}\nn:\n  <<: *base\n  b: 2",
    "m: &b1 {a: 1}\nn: &b2 {c: 2}\no:\n  <<: [*b1, *b2]\n  d: 3",
    "a: 1\na: 2",
    # NOTE: '1: x\ntrue: y' is deliberately absent: python dicts collide
    # int 1 and bool True as keys (hash(1) == hash(True)); we keep them
    # distinct, which never matters for real plugin docs.
    "1: x\n2: y",
    "k: a: b",  # error (mapping values not allowed)
    "k: - 5",  # error (sequence entries not allowed)
    "a: 1\n---\nb: 2",  # error (two documents)
    "k: # comment\n  v",
    "k:\n  # only comment\nj: 1",
    "k: value - dash",
    "k: 'a: b'",
    "k: http://example.com/x",
    "key.with.dots: v",
    "'quoted key': v",
    '"dq key": v',
    "list:\n  - a: 1\n    b: 2\n  - c: 3",
    "k: |\n  a\n\n\n  b\n",
    "k: >\n  a\n\n  b\n",
    "k:\n- name: x\n  when: a == b\n- name: y",
    "k: []",
    "k: {}",
    "k: [null, ~, 'null']",
    "deep:\n  a:\n    b:\n      c:\n        d: 1",
    "k: word with  spaces ",
    "k: <b>html</b>",
    "k: '{{ template }}'",
    "k: '{{ x | default(3) }}'",
    "unicode: café ☃",
    "k: 'single\n\n  blank'",
    "a:\n  - 1\n  -\n  - 3",
]


def load_docstrings(path: Path, limit_per_file: int = 2):
    """Extract DOCUMENTATION/RETURN string literals from a python file via ast."""
    try:
        tree = ast.parse(path.read_bytes())
    except SyntaxError:
        return []
    out = []
    for node in tree.body:
        if not isinstance(node, ast.Assign):
            continue
        names = [t.id for t in node.targets if isinstance(t, ast.Name)]
        if not any(n in ("DOCUMENTATION", "RETURN", "EXAMPLES") for n in names):
            continue
        if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
            text = node.value.value
            if text.strip():
                out.append(text)
        if len(out) >= limit_per_file:
            break
    return out


def render_expected(text: str):
    """Returns (kind, payload): ('json', str) | ('error', None) |
    ('unserializable', None)."""
    try:
        data = yaml.safe_load(text)
    except Exception:
        return ("error", None)
    try:
        # AnsibleJSONEncoder renders datetimes via .isoformat()
        return (
            "json",
            json.dumps(
                data,
                sort_keys=True,
                indent=4,
                default=lambda o: o.isoformat() if isinstance(o, (datetime.date, datetime.datetime)) else str(o),
            ),
        )
    except Exception:
        return ("unserializable", None)


def zig_str(s: str) -> str:
    """Render a python string as a Zig string literal."""
    out = ['"']
    for ch in s:
        cp = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif cp < 0x20 or cp >= 0x7f:
            out.append(f"\\u{{{cp:x}}}")
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def main() -> None:
    sources = list(SYNTHETIC)
    label_hints = ["synthetic"] * len(sources)

    if len(sys.argv) > 1:
        root = Path(sys.argv[1]) / "ansible_collections"
        files = sorted(root.glob("*/*/plugins/modules/*.py"))
        files += sorted(root.glob("*/*/plugins/lookup/*.py"))[:10]
        files += sorted(root.glob("*/*/plugins/filter/*.py"))[:10]
        count = 0
        for f in files:
            if count >= 60:
                break
            for text in load_docstrings(f):
                sources.append(text)
                label_hints.append(f.name)
                count += 1
                if count >= 60:
                    break

    lines = []
    lines.append("//! GENERATED by tools/gen_yaml_corpus.py — do not edit.")
    lines.append("//! Differential fixtures: expected output computed with")
    lines.append("//! PyYAML safe_load + json.dumps(sort_keys=True, indent=4).")
    lines.append("")
    lines.append("pub const Case = struct {")
    lines.append("    label: []const u8,")
    lines.append("    source: []const u8,")
    lines.append("    /// null: parse error expected;")
    lines.append("    /// \"unserializable\": parses, but json.dumps fails;")
    lines.append("    /// otherwise: exact expected json.dumps output.")
    lines.append("    expected: ?[]const u8,")
    lines.append("};")
    lines.append("")
    lines.append("pub const cases = [_]Case{")
    skipped = 0
    for label, text in zip(label_hints, sources):
        kind, payload = render_expected(text)
        if kind == "error":
            # Only keep error expectations when pyyaml's failure is one we
            # intend to reproduce; skip scanner quirks we don't model.
            exp = "null"
        elif kind == "unserializable":
            exp = zig_str("unserializable")
        else:
            if "\\u" in payload or True:
                exp = zig_str(payload)
        lines.append(f"    .{{ .label = {zig_str(label)}, .source = {zig_str(text)}, .expected = {exp} }},")
    lines.append("};")
    lines.append("")

    out = Path(__file__).resolve().parent.parent / "src" / "yaml_corpus.zig"
    out.write_text("\n".join(lines))
    print(f"wrote {out} with {len(sources)} cases ({skipped} skipped)")


if __name__ == "__main__":
    main()
