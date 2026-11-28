# Embedding zig-adoc

This document is the embedding guide for consumers that replace an
`ansible-doc` subprocess with in-process calls (zals is the reference
consumer; see `docs/zals-integration.md` for its migration plan). The
library surface is `@import("adoc")`.

## The two inputs

Everything the library needs is derived from two inputs, mirroring
ansible-doc's own resolution:

- `ansible_home` — the installed `ansible` python package directory
  (e.g. `<venv>/lib/python3.13/site-packages/ansible`);
- `collections_paths` — collection search-path roots, each containing
  `ansible_collections/` (the venv's site-packages root plus the
  configured `ANSIBLE_COLLECTIONS_PATH` and the defaults
  `~/.ansible/collections`, `/usr/share/ansible/collections`).

### ansible_home discovery

You should not have to derive `ansible_home` yourself. `adoc.ansible_home`
ships the platform-specific resolvers:

```zig
// From a virtualenv root (the dir containing bin/ + pyvenv.cfg):
const home = try adoc.ansible_home.fromVenv(a, io, venv_root);

// From a path to an ansible CLI executable (e.g. the venv's ansible-doc):
const home = try adoc.ansible_home.fromExecutable(a, io, exe_path, path_env);
```

`fromExecutable` resolves venv layouts (`<root>/bin`,
`<root>/Lib/site-packages`), system layouts (`lib/python3.X/site-packages`,
Debian's `lib/python3/dist-packages`, `lib64`), `/usr/local` prefixes, and
bare names via a PATH value (pass `null` to skip PATH resolution). Both are
pure filesystem lookups — no python is executed. pipx-style symlinked
shims are not resolved; pass the real venv or the executable inside it.

## ansible-core version contract

Parity is pinned to a specific ansible-core line (see `docs/parity.md` and
the support matrix in the README). The parts of the dump that are
vendored per release — the `keyword` section (`src/keywords_data.json`) and
the Jinja2 builtin filter/test stub data (`src/jinja_data.json`) — are
byte-exact only for that line, and loader/doc semantics drift between
minors.

The library makes the installed version observable and the policy
explicit:

```zig
const v = try adoc.core.probe(a, io, ansible_home);  // reads release.py /
                                                    // dist-info METADATA
switch (adoc.core.support(v)) {
    .supported => {},      // same major.minor as the pin (2.22.x)
    .untested => {},       // stable core, different minor
    .unsupported => {},    // pre-release or different major
}
```

- `adoc.core.pinned` is the parity line (`2.22.0`).
- `v.raw` is the full `__version__` text — use it for cache
  fingerprinting (the equivalent of zals's `ansible-doc --version`
  subprocess call).
- `dump.Env.check_core_version` (default **true**) enforces the contract:
  a dump over an unsupported core fails with `error.UnsupportedCore`
  instead of silently emitting pinned-line-shaped output. Consumers that
  implement their own policy (probe + fallback to the subprocess path)
  can set it to false — if you only consume the `module` section, the
  drift risk is limited to loader behavior, since module docs are read
  live from disk.

## Persistent query handle

`dump.writeDumpTo` and `dump.dumpEntriesTo` rebuild collection discovery
and the plugin registry per call — right for one-shot dumps, wasteful for
a server that keeps a docs library per workspace. `adoc.query.Query` is
the long-lived handle:

```zig
var q = try adoc.query.Query.init(a, io, ansible_home, collections_paths, .{});
defer q.deinit();

// ansible-doc -l --json -t module equivalent (sorted, caller-allocated):
const catalog = try q.moduleCatalog(a);   // []{ name, short_description }

// ansible-doc --json -t module NAME equivalent (single-plugin fetch):
const entry = try q.getModuleDocs(out_allocator, "community.general.archive");

// The listed module set (zals's redirect-aware module index):
const fqcns = try q.moduleFqcns(a);
```

- `getPluginDocs`/`getModuleDocs` allocate the returned entry tree from a
  caller-provided allocator; transient staging is recycled internally, so
  per-fetch memory is bounded by the plugin's own docs. `null` means "not
  found" (ansible-doc's skip-with-warning); `.failed` carries the error
  message text.
- A `Query` is single-threaded: the registry mutex protects internal
  caches, not concurrent fetches. Call it from one thread or serialize.
- `q.coreVersion()` / `q.coreSupported()` expose the version contract
  above on the handle.

This one handle replaces, for zals, the `loadCatalog`, `fetchOne`, and
hand-rolled redirect-scan subprocess/scan code paths.

## One-shot dumps

```zig
// JSON text (byte-identical to ansible-doc --metadata-dump):
var aw: std.Io.Writer.Allocating = .init(a);
const stats = try adoc.dump.writeDumpTo(env, .{
    .types = &.{.module},       // module section only
    .include_roles = false,
    .include_keywords = false,
}, &aw.writer);

// Values, no JSON round-trip: a callback per (section, name, entry):
const stats = try adoc.dump.dumpEntriesTo(env, options, .{
    .ctx = &my_sink,
    .onSection = myOnSection,
    .onEntry = myOnEntry,       // (name, docs.Entry) — copy what you keep,
                                // values are recycled after the callback
});
```

Both share one pipeline and one entry order (sections sorted by name,
entries sorted by name) — the values path is a thin wrapper over the
parity-tested JSON path. `docs.Entry` is either `.docs` (an
`adoc.value.Value` tree with `doc`/`examples`/`return`/`metadata` keys) or
`.failed` (ansible-doc's error message text; embedders decide whether to
treat it as a hard failure — the dump does when `no_fail_on_errors` is
false).

## Cancellation

`Env.cancel` takes a `*std.atomic.Value(bool)`; set it (e.g. from an LSP
shutdown handler) to abort a running dump with `error.Cancelled`.
Cancellation is cooperative: checked between extraction tasks, so latency
is bounded by one plugin-doc extraction.

```zig
var shutdown = std.atomic.Value(bool).init(false);
const stats = adoc.dump.writeDumpTo(.{ .cancel = &shutdown, ... }, ...) catch |err| switch (err) {
    error.Cancelled => ...,
    else => ...,
};
```

## Structured outcome (Stats)

Every dump returns (or, via `Env.stats`, writes to an out-parameter even
on failure) a `Stats`:

```zig
pub const Stats = struct {
    listed: usize,          // plugin tasks queued
    emitted: usize,         // entries emitted (docs or error)
    errored: usize,         // plugin errors
    skipped: usize,         // unresolvable plugins (warning + skip)
    first_failure: ?Failure, // { section, name, message }
};
```

Use it for bootstrap logging; the CLI prints `first_failure` as its
fail-fast error (which plugin and why, like ansible-doc).

## Threading guidance for servers

- `Env.parallel = false` extracts every task inline on the calling thread
  with the same bounded memory — recommended when embedding, since the
  dump then runs on your own (bounded) worker pool instead of spawning
  per-core threads.
- `Env.worker_count` caps the extraction thread count when parallel is
  enabled.
