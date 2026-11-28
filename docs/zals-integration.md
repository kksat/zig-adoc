# zals integration proposal: replacing the `ansible-doc` subprocess

zals currently shells out to `ansible-doc` in three places
(`src/services/docs.zig`):

| call site | command | purpose |
| --- | --- | --- |
| `loadMetadataDump` | `ansible-doc --metadata-dump` | bulk-load docs for every installed module |
| `loadCatalog` | `ansible-doc -l --json -t module` | name → short description catalog |
| `fetchOne` / `fetchMany` | `ansible-doc --json -t module <names>` | on-miss doc fetches |

With zig-adoc, all three become **in-process lookups**:
`--metadata-dump` is exactly what the library reproduces (byte-identical to
ansible-core 2.22.0 for community.general 11.4.0 + ansible.builtin), so the
catalog is the set of `all.module` keys with each `doc.short_description`,
and per-module fetch is a map lookup. Better: `adoc.query.Query` is the
persistent per-context handle — `moduleCatalog()` (the `-l --json`
equivalent), `getModuleDocs(name)` (the on-miss fetch), `moduleFqcns()`
(the redirect-aware index), all over one long-lived registry — see
`docs/embedding.md` for the full surface. In-process cost for the community.
general + builtin corpus is ~0.14 s and ~10 MB peak RSS in ReleaseFast
(multi-threaded across cores; `Env.parallel = false` restores single-threaded
extraction): the dump is **streamed** — plugin docs are extracted on worker
threads into a bounded pool of recyclable arenas and serialized in output
order, so memory does not scale with the catalog size. The subprocess costs
a python interpreter boot, minutes of plugin loading, and ~174 MB RSS on
top.

## Package interface

Add the dependency the same way `zig_cel` is consumed:

```zig
// build.zig.zon
.adoc = .{
    .url = "https://github.com/kksat/zig-adoc/archive/<rev>.tar.gz",
    .hash = "adoc-...",
},

// build.zig
const adoc_dep = b.dependency("adoc", .{ .target = target, .optimize = optimize }).module("adoc");
// mod (zals) gains .{ .name = "adoc", .module = adoc_dep }
```

The library surface (`@import("adoc")`):

```zig
pub const dump = struct {
    pub const Env = struct {
        a: std.mem.Allocator,          // arena; owns listings and registry caches
        io: std.Io,                    // injected fs/io (tests can fake it)
        ansible_home: []const u8,      // path to the `ansible` python package
        collections_paths: []const []const u8, // roots containing ansible_collections/
        roles_paths: []const []const u8 = &.{},
        legacy_roots: []const []const u8 = &.{},
        parallel: bool = true,         // worker-thread extraction (false for LSP embedding)
        worker_count: ?usize = null,   // extraction thread cap
        cancel: ?*std.atomic.Value(bool) = null, // cooperative shutdown token
        check_core_version: bool = true, // error.UnsupportedCore off the parity line
        stats: ?*Stats = null,         // outcome out-param (survives errors)
    };
    pub const Options = struct {
        no_fail_on_errors: bool = false,   // error entries instead of error.Failed
        types: ?[]const model.PluginType = null, // e.g. &.{.module}
        include_roles: bool = true,
        include_keywords: bool = true,
    };
    /// Streams the full json.dumps(sort_keys=True, indent=4) document to
    /// `w` (plus the trailing print() newline). Extraction results are
    /// written and released as the stream progresses, so peak memory stays
    /// bounded by the extraction window, not the catalog. Returns outcome
    /// counters (first plugin failure, listed/errored/skipped counts).
    pub fn writeDumpTo(env: Env, options: Options, w: *std.Io.Writer)
        (error{ OutOfMemory, Failed, UnsupportedCore, Cancelled } || std.Io.Writer.Error)!Stats;
    /// The same pipeline feeding (name, docs.Entry) values to a callback
    /// sink — no JSON text round-trip (see docs/embedding.md).
    pub fn dumpEntriesTo(env: Env, options: Options, sink: Sink) anyerror!Stats;
};
pub const query = struct { ... };  // persistent per-context handle:
                                   // moduleCatalog / getModuleDocs / moduleFqcns
pub const core = struct { ... };   // ansible-core version probe + support matrix
pub const ansible_home = struct { ... }; // fromVenv / fromExecutable resolvers
pub const value = struct { ... };   // Value: null|bool|int|float|string|list|map|timestamp
pub const model = struct { ... };   // PluginType
```

`Value` is an append-only arena tree (like the CEL values zals already
consumes): maps are ordered with `get/put`, and `writeJson` reproduces
`json.dumps(..., sort_keys=True, indent=4)` — `toJson` gives the exact
`ansible-doc --metadata-dump` bytes if they are ever needed verbatim.
`dumpEntriesTo` skips the text form entirely when ingesting into
`DocsLibrary`.

## Suggested zals-side change

`DocsLibrary.loadMetadataDump` keeps its shape but stops spawning: stream
the dump into a buffer (or straight into the on-disk cache file) and ingest
it with the existing JSON ingestion —

```zig
pub fn loadMetadataDump(self: *DocsLibrary) bool {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();

    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    _ = adoc.dump.writeDumpTo(.{
        .a = arena.allocator(),
        .io = self.io,
        .ansible_home = self.ansible_home,        // from the selected venv
        .collections_paths = self.collections_paths, // already computed for exec env
        .parallel = false,                        // run on zals's own pool thread
    }, .{
        .no_fail_on_errors = false,
        .types = &.{.module},
        .include_roles = false,
        .include_keywords = false,
    }, &aw.writer) catch return false;

    self.ingestModulesJson(aw.written()) catch return false; // existing json ingestion
    return self.modules.count() > 0;
}
```

(The module filter keeps the buffer small — only the `module` section is
emitted — and `ingestModulesJson` is the ingestion zals already runs over
the subprocess output, now fed the identical bytes in-process. If even the
buffered section is too large, point `writeDumpTo` at a temp file and stream
the parse; the writer interface accepts any `std.Io.Writer`.)

`loadCatalog` and `fetchMany` then become reads against the populated
library (they already exist as `findModule`; after a successful
`loadMetadataDump` every installed module is present, so the remaining
`ansible-doc` subprocesses only serve as a fallback when the dump fails —
or can be dropped along with the `Runner` plumbing for docs entirely).
Longer term the whole per-context surface maps onto one
`adoc.query.Query` (see `docs/embedding.md`): `moduleCatalog()` replaces
`loadCatalog`, `getModuleDocs()` replaces the on-miss `fetchOne`, and
`moduleFqcns()` replaces zals's own redirect-aware `module_index.zig`
scan — without paying a full dump per context.

## venv / execution-context mapping (ADR-0037)

zals resolves collections per workspace with a selected virtualenv. The
subprocess world passes that as `ANSIBLE_COLLECTIONS_PATH` plus the venv's
`PATH`. The in-process equivalent needs exactly two inputs, both of which
zals already computes:

- `ansible_home`: use `adoc.ansible_home.fromVenv(venv_root)` (or
  `fromExecutable(<venv>/bin/ansible-doc, PATH)`) instead of deriving
  `<venv>/lib/python3.X/site-packages/ansible` by hand — the resolvers
  cover the POSIX/Windows/system-install layouts so zals doesn't have to
  maintain them.
- `collections_paths`: the venv's collection roots (`<venv>` site-packages
  `ansible_collections` plus the configured `ANSIBLE_COLLECTIONS_PATH` and
  the defaults `~/.ansible/collections`, `/usr/share/ansible/collections`).

Everything else (plugin routing, runtime.yml, doc fragments, jinja2
sidecars, builtin scan) is derived from those paths, matching
ansible-doc's own resolution.

## ansible-core version contract and fallback

zals's batched fallback exists because users run whatever core their venv
has. zig-adoc makes that contract explicit instead of heuristic:

- `adoc.core.probe(ansible_home)` reads the installed `__version__`
  (zals can fold `v.raw` into `computeFingerprint`, replacing the
  `ansible-doc --version` subprocess call);
- `Env.check_core_version = true` (the default) fails the dump with
  `error.UnsupportedCore` when the installed core is off the parity line —
  zals maps that to `return false` and falls back to the subprocess
  cleanly, never silently consuming 2.22-shaped output for a 2.18 venv;
- a finer policy (e.g. allow the module-only dump on adjacent minors,
  where no vendored data is involved) can probe via `adoc.core.support`
  and set `check_core_version = false` deliberately.

## Versioning and the keyword data caveat

The dump's `keyword` section is vendored per ansible-core release
(`src/keywords_data.json`, generated by `tools/gen_keywords.py`); it is
byte-exact for the pinned 2.22.x line. zals does not consume the keyword
section (it has its own keyword docs), so pass `.include_keywords = false`
and the caveat disappears. The plugin/module sections contain no vendored
data — they are read live from the collections and `ansible_home`.

The comparison harness (`zig build compare`) pins
`ansible-core==2.22.0` + `community.general==11.4.0` and demands
byte-identical output; bumping the pin regenerates `keywords_data.json`
and `jinja_data.json` and surfaces any behavioral drift as a diff.

## Migration path

1. Add the `adoc` dependency (tagged tarball — see "Releases" in the
   README for the pin/upgrade procedure).
2. Add `ingestAdocModules` next to `ingestDocs`; keep `loadMetadataDump`'s
   signature and bool result so callers (bootstrap, cache seeding) are
   untouched. Keep `ansible_home`/`collections_paths` on `DocsLibrary`,
   populated from the selected-venv context via `adoc.ansible_home`.
   Wire `Env.stats` and `Env.cancel` into zals's bootstrap logging and
   shutdown token while you're there.
3. Flip `loadMetadataDump` to the in-process call behind the existing
   cache fingerprint (the on-disk cache format is unaffected — it stores
   the ingested module view, not the dump). Map `error.UnsupportedCore`
   to the existing subprocess fallback path.
4. Let `loadCatalog`/`fetchMany` remain as subprocess fallbacks initially;
   once the in-process dump is trusted, fold them into `adoc.query.Query`
   reads and drop the docs `Runner` dependency (one less exec surface in
   the server).

## What is deliberately out of scope

- `-s/--snippet`, text formatting, `-j` per-plugin views: LSP consumers
  want the data, not the terminal rendering.
- `ansible-galaxy`-style artifact caching or network installs: the library
  only reads what is already on disk, like `ansible-doc` itself.
