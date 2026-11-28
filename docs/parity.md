# `ansible-doc --metadata-dump` semantics (ansible-core 2.22)

This document records the exact behavior of `ansible-doc --metadata-dump`
as implemented by ansible-core, which zig-adoc must reproduce. References are
to ansible-core 2.22 sources (`lib/ansible/...`); the pinned reference
version for comparison tests lives in the harness venv.

## Top-level shape

`DocCLI.run()` (`cli/doc.py`) with `--metadata-dump`:

1. Ignores the `-t/--type` restriction; iterates **all** of
   `TARGET_OPTIONS = DOCUMENTABLE_PLUGINS + ('role', 'keyword')` in order:
   `become, cache, callback, cliconf, connection, httpapi, inventory,
   lookup, netconf, shell, vars, module, strategy, test, filter, role,
   keyword`.
2. Builds `docs['all'][ptype]`:
   - `role`: `_create_role_list()` then `_create_role_doc(role_names,
     entry_point=None, fail_on_errors=no_fail)`; entry point filter `None`
     means all entry points are kept.
   - `keyword`: `_get_keywords_docs(_list_keywords().keys())`.
   - everything else: `_list_plugins(ptype, None)` for names, then
     `_get_plugins_docs(ptype, names, fail_ok=(ptype in ('test','filter')),
     fail_on_errors=no_fail)`.
3. Prints with `json_dump(docs)` =
   `json.dumps(structure, cls=AnsibleJSONEncoder, sort_keys=True, indent=4)`
   followed by a newline (`display.display`). Keys are sorted recursively;
   non-ASCII is `\uXXXX`-escaped; Python `repr` float formatting.

`no_fail` is **True by default** (the `--no-fail-on-errors` flag inverts it:
without the flag ansible-doc *fails* on the first plugin error; with it, the
error is reported inside the JSON as
`{"error": "Missing documentation (or could not parse documentation): <msg>."}`
or `{"error": "No valid documentation found"}`).

## Collection and plugin discovery

- Collection search paths: `ANSIBLE_COLLECTIONS_PATH` / ansible.cfg
  `collections_paths`, defaults `~/.ansible/collections:/usr/share/ansible/collections`.
- `list_collections()` (`collections/list.py`) yields each collection
  directory (`<root>/<namespace>/<collection>/`) that has a
  `galaxy.yml` or `MANIFEST.json` (`find_existing_collections`), deduped by
  FQCN (first path wins).
- Synthetic collections are prepended: `ansible.builtin` (plugins from the
  ansible-core install: `ansible/modules`, `ansible/plugins/<type>`) and
  `ansible.legacy` (configured legacy plugin paths, usually empty in a clean
  environment).
- `list_collection_plugins()` (`plugins/list.py`) scans, per collection:
  - `module` type: `plugins/modules/` (note `COLLECTION_PTYPE_COMPAT` maps
    `module` → `modules`).
  - other types: `plugins/<ptype>/`.
  - Recursion into subdirectories adds path components to the plugin name
    (e.g. `plugins/modules/sub/mod.py` → `ns.coll.sub.mod`). For synthetic
    collections (`ansible.builtin`, `ansible.legacy`) recursion only happens
    when the subdir contains `__init__.py`.
  - Files starting with `.` or `__` are skipped; `REJECT_EXTS` and
    `.yml/.yaml/.json` are skipped; symlinks are skipped (aliases must be
    documented in the `aliases` field); `IGNORE_FILES`
    (COPYING/CONTRIBUTING/LICENSE/README/VERSION/GUIDELINES/MANIFEST/Makefile)
    skipped; per-type ignore lists (`module`: `async_wrapper`,
    `cache`: `base`) skipped.
  - `test`/`filter`: names come from importing the file and calling the
    `FilterModule.filters()` / `TestModule.tests()` method — static
    extraction must read the returned dict literal keys (multiple plugins
    per file; names may differ from the file name).
  - `test`/`filter` only: after scanning all collections, every Jinja2
    builtin (`jinja2.defaults.DEFAULT_FILTERS`/`DEFAULT_TESTS`, identifier
    names) is added as an `ansible.builtin.<name>` plugin unless a plugin
    with that name was already listed ("not shadowed in Ansible"). These
    entries have no backing file; their docs are the synthesized Jinja2
    stub (see below).
- `ansible.legacy` also resolves legacy config paths
  (`~/.ansible/plugins/<type>`, `/usr/share/ansible/plugins/<type>`, plus
  `-M` args). Names from `ansible.legacy` paths that shadow a builtin get
  `ansible.builtin.` FQCN treatment via `get_composite_name`.

## Plugin routing (`meta/runtime.yml`)

When resolving a plugin for docs, the loader follows
`plugin_routing.<ptype>.<name>.redirect` entries (must be FQCNs), skipping
tombstones (removed plugins raise) and noting deprecations. The doc entry is
keyed by the **listed** name but `doc.plugin_name` and
`doc.collection` reflect the **resolved** plugin
(`context.resolved_fqcn`, `context.plugin_resolved_collection`).

## Docstring reading (`parsing/plugin_docs.py`)

`read_docstring(filename)`:

- `.yml`/`.yaml` sidecar files: parse the YAML file and take its
  `DOCUMENTATION` / `EXAMPLES` / `RETURN` / `ANSIBLE_METADATA` keys.
- `.py` files: the tokenizer path (`read_docstring_from_python_module`) has
  a dead guard (`token.start == 1` compares a tuple to an int), so the
  AST fallback (`read_docstring_from_python_file`) is what actually runs:
  - Module-level `ast.Assign` nodes whose target is a bare `Name` in
    {`DOCUMENTATION`, `EXAMPLES`, `RETURN`, `ANSIBLE_METADATA`}.
  - Dict-literal values go through `ast.literal_eval`; string constants are
    YAML-parsed (`EXAMPLES` is kept as the raw string).
  - Only the *last* assignment wins (ordinary Python module execution
    order, one entry per var name).

`get_plugin_docs()` (`utils/plugin_docs.py`) then:

- locates the docfile: the resolved plugin file if its extension is a doc
  extension, else an adjacent sidecar (`<name>.yml` next to `<name>.ps1`
  etc.),
- `get_docstring(...)`:
  - `collection_name = context.plugin_resolved_collection`
  - `add_collection_to_versions_and_dates(doc, collection_name,
    is_module=(ptype == 'module'))`: adds
    `version_added_collection = <collection>` next to every
    `version_added` (top-level doc, options, suboptions, attributes, env/
    ini/vars specifiers, return values and their `contains`), and
    `collection_name`/`removed_from_collection` fields into `deprecated`
    maps (`removed_in`/`removed_at_date` for modules and top-level,
    `version` for option-level deprecations). Sets fragment-relative
    version fields to the fragment's own collection.
  - `add_fragments(doc, filename, fragment_loader, is_module)`:
    - `extends_documentation_fragment` (string or list) entries name
      doc-fragment plugins (`plugins/doc_fragments/` of any collection or
      builtin; resolved via the routing-aware fragment loader).
    - A `name.VAR` suffix requests a non-`DOCUMENTATION` attribute of the
      fragment module (uppercased).
    - Fragment YAML is parsed, `add_collection_to_versions_and_dates` runs
      with the *fragment's* collection, `notes` and `seealso` lists are
      appended to the doc, and `options`/`attributes` maps are merged
      recursively-ish: on key collision, mappings update, sequences are
      unioned and sorted (`sorted(frozenset(a+b))`), scalars overwrite.
    - Unknown fragments raise (whole plugin becomes an error entry under
      `--no-fail-on-errors`).
  - same version/date decoration for `RETURN` (return_docs mode).
- adds `doc.filename`, `doc.collection`, `doc.plugin_name`
  (`resolved_fqcn`).

`_combine_plugin_doc()` wraps it as
`{"doc": ..., "examples": <str or null>, "return": ..., "metadata": <ANSIBLE_METADATA or null>}`
and for modules sets `doc.has_action` (True iff a same-named action plugin
exists, i.e. `ansible/plugins/action/<name>.py` or routed equivalent).

**Jinja2 builtin stubs** (`test`/`filter` only): when loading real
documentation for a plugin raises (missing docs, parse failure, …) and the
plugin name matches a Jinja2 builtin, `DocCLI
._get_plugin_docs_with_jinja2_builtins` synthesizes a stub instead of an
error entry: `doc` gets `collection: ansible.builtin`, `plugin_name:
ansible.builtin.<name>`, `filename: ""`, `short_description` and a
three-element `description` (the jinja2 docstring first sentence, "This is
the Jinja builtin <type> plugin '<name>'.", a `See:` URL), with
`examples`/`return`/`metadata` null. The names and descriptions come from
the jinja2 package's docstrings (vendored in `src/jinja_data.json`,
generated by `tools/gen_jinja_plugins.py` under the pinned environment).

Notes on specific behaviors:

- `version_added: 2.10` in YAML is the float `2.1` (PyYAML 1.1 resolver);
  quoted values stay strings.
- `metadata` is only non-null when the plugin file has an
  `ANSIBLE_METADATA` dict literal; modern collections don't have one.
- `examples` keeps the raw string content (with Python escape processing
  for non-raw literals).
- JSON serialization failures (non-string dict keys with mixed types etc.)
  are caught under `--no-fail-on-errors` as
  `{"error": "Cannot serialize documentation as JSON: <msg>"}`.

## Roles (`cli/doc.py` RoleMixin)

- Roles are found in the configured roles path (plus `<basedir>/roles`,
  `<basedir>`) and in every collection's `roles/` directory
  (`_find_all_collection_roles`).
- Listing: `meta/main.yml` (metadata: galaxy_info standalone/description)
  plus `meta/argument_specs.yml` (entry points: short_description,
  description, author, options; options support the same argument-spec
  fields as module options).
- Dump output per role: `{"collection": <ns.coll or "">, "entry_points":
  {name: short_description-or-...}, "path": <role dir>}` for listing, and
  full arg-spec docs keyed by entry point for the dump.

## Keywords (`cli/doc.py`)

- `_list_keywords()` reads `ansible/keyword_desc.yml` from the ansible-core
  package.
- `_get_keywords_docs()` computes per keyword: `description` (from
  keyword_desc.yml), `applies_to` (which of Play/Role/Block/Task/Handler
  have the field attribute), `type` (`isa`), `template`
  (implicit/static/explicit), `alias`, `priority` — from the Python field
  attribute classes. This data is static per ansible-core version; zig-adoc
  vendors it per supported core version.
- `with_<lookup>` names map to `loop`; `async` maps to `async_val`.

## Deviations (implemented vs. this document)

All in the direction of leniency for input ansible-doc would reject, or
approximation where output is only produced for already-broken plugins:

- error-entry message tails: `ansible-doc` embeds PyYAML/libyaml error
  reprs and python exception text. We reproduce the wrapper format and
  tokenize-level string errors (`ast.parse`-style `unterminated ... string
  literal (detected at line N) (<unknown>, line M)`); our YAML
  parse-failure details differ in text; the comparison gate treats
  error-entry message text as best-effort (presence and structure must
  match).
- python dict key collision `hash(1) == hash(True)`: we keep the keys
  distinct (never occurs in real docs).
- `ansible.legacy` plugin resolution when legacy search paths are
  populated is approximated (builtin-first); legacy paths are normally
  empty.
- the tokenizer pre-scan only models string-literal errors (unterminated
  single/triple-quoted string literals); other SyntaxError kinds do not
  occur in practice.

Valid collections compare byte-identically; the generated test collection
covers these paths and passes the gate.

## YAML parsing (PyYAML 1.1 via `AnsibleLoader`)

`AnsibleLoader` is SafeLoader + `AnsibleConstructor` (duplicate dict keys
keep the last value, warn) — with libyaml it uses the C parser. zig-adoc
needs the PyYAML resolver semantics for plain scalars:

- null: `~`, `null`, `Null`, `NULL`, empty
- bool: `yes|Yes|YES|no|No|NO|true|True|TRUE|false|False|FALSE|on|On|ON|
  off|Off|OFF`
- int: `[-+]?[0-9]+`, `0x...`, `0o...`, `0b...`, `[-+]?[1-9][0-9_]*`
  (underscores), and YAML 1.1 sexagesimal `[-+]?[1-9][0-9_]*(:[0-5]?[0-9])+`
- float: `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`, `.inf`,
  `.nan`, sexagesimal floats
- everything else: string

Duplicate mapping keys: last value wins. Block mappings/sequences, flow
collections, literal/folded block scalars with chomping/indent indicators,
plain multi-line scalars, quoted scalars with escapes, anchors/aliases, and
comments must all be supported.
