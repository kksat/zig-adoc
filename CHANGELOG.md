# Changelog

All notable changes to zig-adoc are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
adopts semantic versioning: consuming the library as a Zig dependency is
the supported API surface (`@import("adoc")`), so breaking changes to it
bump the major version.

## 0.2.0 — embedding surface

This release turns the one-shot dump library into an embeddable
replacement for the `ansible-doc` subprocess (zals is the target
consumer). Byte-identical parity with the pinned ansible-core 2.22.0 is
unchanged (`zig build compare` passes byte-for-byte over
community.general 11.4.0 + the edge-case fixture collection + full
ansible.builtin).

### Added

- **ansible-core version contract** (`adoc.core`): `probe()` reads the
  installed `__version__` from `ansible_home` (release.py, with a
  dist-info METADATA fallback), `support()` classifies it against the
  parity pin (`supported` / `untested` / `unsupported`), and
  `dump.Env.check_core_version` (default true) fails the dump with
  `error.UnsupportedCore` instead of silently emitting pinned-line-shaped
  output for a different release. `Version.raw` is suitable for cache
  fingerprinting. The CLI gained `--allow-unsupported-core` for the
  comparison harness.
- **`ansible_home` resolvers** (`adoc.ansible_home`): `fromVenv(root)` and
  `fromExecutable(path, PATH)` locate the installed ansible package
  across venv, Windows, and system-install site-packages layouts, so
  embedders don't re-implement platform quirks.
- **Persistent query handle** (`adoc.query.Query`): a long-lived,
  per-context handle over one collection-path context with
  `moduleCatalog()` (the `ansible-doc -l --json -t module` equivalent),
  `getModuleDocs(name)` / `getPluginDocs(type, name)` (single-plugin
  fetch, no full dump), `moduleFqcns()` / `pluginNames(type)` (the
  redirect-aware listing), and `coreVersion()` / `coreSupported()`.
- **Values API** (`dump.dumpEntriesTo`): the same extraction pipeline
  feeding `(name, docs.Entry)` values to a callback sink — no JSON text
  round-trip for embedders. The JSON path remains the parity-tested
  reference; both share one pipeline and entry order.
- **Cancellation** (`dump.Env.cancel`): cooperative shutdown token; a set
  token aborts a running dump with `error.Cancelled` (latency bounded by
  one plugin-doc extraction).
- **Structured outcome** (`dump.Stats`): every dump reports
  listed/emitted/errored/skipped counts and the first plugin failure
  (section, FQCN, ansible-doc's message text); returned from the dump or
  available on error paths via `dump.Env.stats`. The CLI now prints which
  plugin failed and why in fail-fast mode.
- **`dump.Env.worker_count`**: explicit extraction thread cap alongside
  the existing `parallel` switch (embedders are advised to use
  `parallel = false`; see docs/embedding.md).
- **Offline golden test** (`zig build test`): the full dump over the
  checked-in edge-case collection compared byte-for-byte against
  `test/golden/metadata-dump.json` (path-normalized) — a cheap,
  network-free parity canary for downstream CI. Regenerate with
  `zig build test -Dregen-golden=true`.
- **CI** (`.github/workflows/ci.yml`): unit + golden tests on
  Linux/macOS/Windows and the full `zig build compare` parity gate on
  every push, plus a weekly scheduled drift probe and a
  `workflow_dispatch` input to compare against an arbitrary ansible-core
  version.

### Changed

- `dump.writeDumpTo` now returns `Stats` (was `void`) and can fail with
  `error.UnsupportedCore` / `error.Cancelled` in addition to the previous
  error set.
- `docs.getPluginDocs` no longer returns `error.Failed` for plugin
  failures; it always returns the failure as a `.failed` entry carrying
  ansible-doc's message text, and callers decide the policy (the strict
  dump still aborts with `error.Failed`).
- `fsio.join` joins all passed path components (it previously
  concatenated only the first two; all in-tree callers passed exactly
  two, so behavior is unchanged for them).
- The CLI's fail-fast staging file honors `TMPDIR`/`TEMP`/`TMP` instead
  of hardcoding `/tmp`, unblocking manual verification on Windows.

## 0.1.0

Initial release: pure-Zig reimplementation of
`ansible-doc --metadata-dump` with byte-identical output for the pinned
ansible-core line. PyYAML-compatible YAML 1.1 parser
(differential-tested against PyYAML), Python `ast`-semantics docstring
extraction, collection/plugin/redirect discovery, doc-fragment merging,
streaming parallel dump pipeline with bounded memory, and the
`zig build compare` parity gate against community.general 11.4.0 + a
generated edge-case collection + full ansible.builtin.
