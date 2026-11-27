# zig-adoc

A pure-Zig reimplementation of `ansible-doc --metadata-dump`
([zals](https://github.com/kksat/zals) currently shells out to `ansible-doc`
to load its module docs catalog; this library replaces that subprocess with
in-process code, the same way [zig-cel](https://github.com/kksat/zig-cel)
replaced the CEL evaluator).

`ansible-doc --metadata-dump` walks every installed collection (plus
`ansible.builtin`), parses each plugin's `DOCUMENTATION` / `EXAMPLES` /
`RETURN` / `METADATA` blocks, resolves documentation fragments and plugin
routing, and prints one JSON document of the shape:

```json
{"all": {"module": {"ns.coll.plugin": {"doc": {...}, "examples": "...",
 "metadata": null, "return": {...}}}, ...}}
```

zig-adoc produces byte-compatible output (same value shapes, key sorting,
indent, and ASCII escaping as `json.dumps(..., sort_keys=True, indent=4)`)
without a Python runtime. Parity is pinned to a specific ansible-core
release and checked by comparison tests against real `ansible-doc` output
using `community.general` and a generated collection exercising edge cases.

## Status

Early development. See `docs/` for the recorded `--metadata-dump` semantics
and the parity plan.

## Usage

```
zig build test            # unit tests
zig build                 # build the adoc CLI
adoc --metadata-dump      # print the metadata dump JSON
```

## License

GNU General Public License v3.0 — same as ansible-core.
