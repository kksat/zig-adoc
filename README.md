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

Complete for the pinned reference version, with **byte-identical output**:
`zig build compare` runs real `ansible-doc --metadata-dump` (pinned
ansible-core 2.22.0) against `adoc --metadata-dump` over community.general
11.4.0, a generated edge-case collection (redirects, tombstones, sidecar
docs, fragment variables, roles, error paths), and the full ansible.builtin
set — and requires the outputs to match byte for byte (~8 MB of JSON).
`zig build test` additionally runs an offline golden test over the
edge-case collection (checked-in expected JSON, no network) so downstream
CI can verify cheaply.

Components:

- `value.zig` — arena value model + the exact `json.dumps(sort_keys=True,
  indent=4, ensure_ascii=True)` serializer, including Python float `repr`
  and datetime → ISO behavior;
- `yaml.zig` — PyYAML-compatible YAML 1.1 subset parser (block/flow, all
  scalar styles, anchors/aliases, merge keys, the YAML 1.1 resolution
  quirks), differential-tested against PyYAML on a 169-case corpus
  including real collection DOCUMENTATION strings;
- `pydoc.zig` — static `ast`-semantics docstring/literal extraction;
- `collections.zig` / `plugins.zig` — collection discovery, plugin
  enumeration (incl. static `filters()`/`tests()` extraction for jinja2
  types), `plugin_routing` redirects/tombstones;
- `docs.zig` — fragment resolution and merging, version/collection
  decoration, `has_action`, sidecar docs, and the synthesized Jinja2
  builtin stub docs;
- `dump.zig` — streaming `--metadata-dump` orchestration: bounded-window
  parallel extraction with recyclable per-task arenas, sorted-order JSON
  emission straight to the writer;
- `roles.zig` / `keywords.zig` / `jinja.zig` — role argument specs
  (streamed per role), vendored keyword data, and vendored Jinja2 builtin
  filter/test data for the stub docs;
- `core.zig` — ansible-core version probing and the parity support
  contract;
- `ansible_home.zig` — venv/system site-packages resolvers for the
  installed ansible package;
- `query.zig` — the persistent embedding handle (catalog, single-plugin
  fetch, listings, version check) over one collection-path context.

Known deviations (see `docs/parity.md`): error-entry message tails embed
PyYAML-internal reprs that we approximate, and a few parser leniencies for
invalid input. Valid collections compare byte-identically.

See `docs/embedding.md` for the embedding surface (query handle, values
sink, version contract, cancellation) and `docs/zals-integration.md` for
the proposed zals integration.

## Supported ansible-core versions

Parity is proven per ansible-core line; the installed version is probed
(`adoc.core.probe`, reading `ansible/release.py` or the dist-info
METADATA) and classified:

| installed core | status | behavior |
| --- | --- | --- |
| 2.22.x (pin) | supported | byte-identical, dump proceeds |
| other stable 2.x | untested | dump fails with `error.UnsupportedCore` unless `Env.check_core_version = false` |
| pre-release / other major | unsupported | same — fall back to the subprocess |

The reason for the gate rather than best-effort output: the `keyword`
section and the Jinja2 stub data are vendored per release, and doc-loader
semantics drift between minors — silently emitting 2.22-shaped output for
a 2.18 venv is worse than falling back. Consumers that only need the
`module` section (read live from disk) can probe `adoc.core.support`
themselves and opt out. The comparison harness deliberately runs other
versions: `ANSIBLE_CORE_VERSION=x.y.z zig build compare` (the CLI flag is
`--allow-unsupported-core`).

## Performance

The dump is fully streamed: plugin docs are extracted on worker threads
(one per core; `Env.parallel = false` for single-threaded embedding) into a
bounded pool of recyclable arenas, serialized in output order, and released
as soon as their JSON is on the wire — peak memory does not scale with the
catalog size, only with the in-flight extraction window. Roles and keywords
are streamed per entry the same way, and the fail-fast mode (without
`--no-fail-on-errors`) stages the stream in a temp file so a failing dump
still emits nothing to stdout, like ansible-doc. On the pinned corpus
(community.general 11.4.0 + adoc_test + full ansible.builtin, ~8 MB of
JSON, 4 vCPU), ReleaseFast `adoc --metadata-dump` runs ~35x faster than
`ansible-doc --metadata-dump` at ~5% of its peak memory. Build with
`zig build -Doptimize=ReleaseFast` for production use (the plain
`zig build` debug binary is ~8x slower).

## Usage

```
zig build test            # unit tests + offline golden dump test
zig build test -Dregen-golden=true   # regenerate test/golden/metadata-dump.json
zig build                 # build the adoc CLI
zig build compare         # parity gate vs pinned ansible-doc (network on first run)

adoc --metadata-dump --collections-path ~/.ansible/collections --ansible-home <path-to-ansible-package>
```

The CLI additionally accepts `--no-fail-on-errors` (mirror of the
ansible-doc flag), `--allow-unsupported-core` (skip the version gate; used
by the comparison harness), and `--list-plugins TYPE` (debug listing).

## Embedding

The library is consumable as a Zig dependency (`dep.module("adoc")`);
`docs/embedding.md` is the guide. The short version:

```zig
// resolve inputs
const home = try adoc.ansible_home.fromVenv(a, io, venv_root);
// check the version contract (or rely on Env.check_core_version)
// persistent per-context handle:
var q = try adoc.query.Query.init(a, io, home, collections_paths, .{});
const catalog = try q.moduleCatalog(a);          // ansible-doc -l --json
const docs = try q.getModuleDocs(out, "ns.coll.module"); // --json fetch
// or stream a full dump — JSON text, or values via a callback sink:
const stats = try adoc.dump.writeDumpTo(env, .{ .types = &.{.module} }, &w);
```

Embedders running the dump from their own bounded thread pool (an LSP
server, say) should pass `Env.parallel = false` and wire `Env.cancel` to
their shutdown token; `Env.stats` / the returned `Stats` carry the first
plugin failure and listed/errored/skipped counts for bootstrap logging.

## CI and releases

CI (`.github/workflows/ci.yml`) runs the unit + golden tests on
Linux/macOS/Windows and the full parity gate on every push, with a weekly
scheduled drift probe and a `workflow_dispatch` input to compare against
an arbitrary ansible-core version.

Releases are git tags (`vX.Y.Z`) with a [CHANGELOG.md](CHANGELOG.md)
entry; the API surface for semver purposes is `@import("adoc")`. To pin
or upgrade the dependency in a consumer:

```
zig fetch --save <tarball-url-of-tag>   # e.g. .../archive/v0.2.0.tar.gz
```

then audit the changelog entry for the tag you moved to (breaking
library-surface changes are major-version bumps).

## License

GNU General Public License v3.0 — same as ansible-core.
