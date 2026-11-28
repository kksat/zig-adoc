#!/usr/bin/env bash
# Full pinned comparison (the parity gate): set up the environment, then
# compare adoc's --metadata-dump against ansible-doc for the combined root
# containing community.general and the adoc_test test collection, plus the
# full ansible.builtin set from the pinned ansible-core.
set -euo pipefail
cd "$(dirname "$0")/.."

tools/setup-compare-env.sh

VENV_BIN="$(cd .compare-env/venv/bin && pwd)"
export PATH="$VENV_BIN:$PATH"
ANSIBLE_HOME="$("$VENV_BIN/python3" -c 'import ansible, os; print(os.path.dirname(ansible.__file__))')"
ANSIBLE_HOME="$(cd "$ANSIBLE_HOME" && pwd)"

echo
echo "=== community.general + adoc_test test collection + ansible.builtin ==="
tools/compare.sh "$(cd .compare-env/collections && pwd)" "$ANSIBLE_HOME"
