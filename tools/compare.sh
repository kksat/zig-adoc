#!/usr/bin/env bash
# Compare adoc --metadata-dump against real ansible-doc for a collections root.
#
# Usage: tools/compare.sh <collections-root> [<ansible-home>]
#
# The root must contain ansible_collections/. The ansible-home is the path to
# the ansible python package (for ansible.builtin); defaults to the one next
# to the ansible-doc binary on PATH.
set -euo pipefail

ROOT="$(cd "${1:?usage: compare.sh <collections-root> [ansible-home]}" && pwd)"
if [[ $# -ge 2 ]]; then
    ANSIBLE_HOME="$(cd "$2" && pwd)"
else
    # Locate the ansible package of the python that runs ansible-doc.
    ANSIBLE_PY="$(head -1 "$(command -v ansible-doc)" | sed 's/^#!//')"
    ANSIBLE_HOME="$("$ANSIBLE_PY" -c 'import ansible, os; print(os.path.dirname(ansible.__file__))')"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cd "$(dirname "$0")/.."
zig build

echo "ansible-doc: $(ansible-doc --version | head -1)"
echo "ansible-home: $ANSIBLE_HOME"

ANSIBLE_COLLECTIONS_PATH="$ROOT" ansible-doc --metadata-dump --no-fail-on-errors \
    > "$WORK/want.json" 2> "$WORK/want.err" || true
# --allow-unsupported-core: the harness deliberately compares against
# whatever ansible-core is installed (ANSIBLE_CORE_VERSION may override the
# pin in setup-compare-env.sh); the version gate is for embedders.
./zig-out/bin/adoc --metadata-dump --no-fail-on-errors --allow-unsupported-core \
    --collections-path "$ROOT" --ansible-home "$ANSIBLE_HOME" \
    > "$WORK/mine.json" 2> "$WORK/mine.err"

# Normalize environment-specific absolute paths.
norm() {
    sed -e "s|$ROOT|<ROOT>|g" -e "s|$ANSIBLE_HOME|<CORE>|g" "$1"
}
norm "$WORK/want.json" > "$WORK/want.norm"
norm "$WORK/mine.json" > "$WORK/mine.norm"

if cmp -s "$WORK/want.norm" "$WORK/mine.norm"; then
    echo "PASS: byte-identical output ($(wc -c < "$WORK/mine.json") bytes)"
    exit 0
fi

# Byte comparison failed: fall back to a semantic comparison that treats
# error entries as equivalent when both sides report an error for the same
# plugin. Error MESSAGE text is a documented deviation (it embeds PyYAML's
# internal error reprs, which we approximate).
python3 - "$WORK/want.norm" "$WORK/mine.norm" <<'PY'
import json, sys

want = json.load(open(sys.argv[1]))
mine = json.load(open(sys.argv[2]))
bad = []
error_only = []
for t in want.get('all', {}):
    w, m = want['all'][t], mine.get('all', {}).get(t, {})
    for k in sorted(set(w) | set(m)):
        if k not in m or k not in w:
            bad.append((t, k, 'missing' if k not in m else 'extra'))
        elif json.dumps(w[k], sort_keys=True) == json.dumps(m[k], sort_keys=True):
            continue
        elif isinstance(w[k], dict) and isinstance(m[k], dict) and 'error' in w[k] and 'error' in m[k]:
            error_only.append((t, k, w[k]['error'], m[k]['error']))
        else:
            bad.append((t, k, 'differs'))

if bad:
    print("FAIL: output differs")
    for t, k, why in bad[:12]:
        print(f"  {t}/{k}: {why}")
    sys.exit(1)

print(f"PASS (semantic): outputs match; {len(error_only)} error entries with differing message text")
for t, k, w_msg, m_msg in error_only[:4]:
    print(f"  {t}/{k}:")
    print(f"    want: {w_msg[:160]}")
    print(f"    mine: {m_msg[:160]}")
PY
exit $?
