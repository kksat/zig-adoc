#!/usr/bin/env bash
# Build the pinned comparison environment under .compare-env/:
#   venv/          ansible-core pinned in requirements.txt
#   collections/   community.general (pinned) + the adoc_test test collection
set -euo pipefail
cd "$(dirname "$0")/.."

# Single source of truth for the pinned ansible-core is requirements.txt
# (kept current by dependabot); extract the exact pins from it.
ANSIBLE_CORE_VERSION="${ANSIBLE_CORE_VERSION:-$(sed -n 's/^ansible-core==\(.*\)$/\1/p' requirements.txt)}"
if [[ -z "$ANSIBLE_CORE_VERSION" ]]; then
    echo "error: ansible-core pin not found in requirements.txt" >&2
    exit 1
fi
JINJA2_VERSION="${JINJA2_VERSION:-$(sed -n 's/^jinja2==\(.*\)$/\1/p' requirements.txt)}"
if [[ -z "$JINJA2_VERSION" ]]; then
    echo "error: jinja2 pin not found in requirements.txt" >&2
    exit 1
fi
COMMUNITY_GENERAL_VERSION="${COMMUNITY_GENERAL_VERSION:-11.4.0}"
# ansible-core 2.22 supports 3.13+; prefer an explicitly supported python.
PYTHON_BIN="${PYTHON_BIN:-$(command -v python3.14 || command -v python3.13 || command -v python3)}"
ENV_DIR=".compare-env"

mkdir -p "$ENV_DIR"

# Rebuild the venv when a pinned version changes (the pins are recorded
# next to the venv at build time).
VENV_PIN="$ENV_DIR/venv-pins"
VENV_PIN_VALUE="ansible-core==$ANSIBLE_CORE_VERSION jinja2==$JINJA2_VERSION"
if [[ -x "$ENV_DIR/venv/bin/ansible-doc" && -f "$VENV_PIN" && "$(cat "$VENV_PIN")" == "$VENV_PIN_VALUE" ]]; then
    echo "==> reusing venv with $VENV_PIN_VALUE"
else
    echo "==> creating venv with $VENV_PIN_VALUE ($PYTHON_BIN)"
    rm -rf "$ENV_DIR/venv"
    "$PYTHON_BIN" -m venv "$ENV_DIR/venv"
    "$ENV_DIR/venv/bin/pip" install --quiet "ansible-core==$ANSIBLE_CORE_VERSION" "jinja2==$JINJA2_VERSION"
    printf '%s\n' "$VENV_PIN_VALUE" > "$VENV_PIN"
fi
echo "==> $($ENV_DIR/venv/bin/ansible-doc --version | head -1)"

CG_DIR="$ENV_DIR/collections/ansible_collections/community/general"
if [[ ! -d "$CG_DIR" ]]; then
    echo "==> downloading community.general==$COMMUNITY_GENERAL_VERSION"
    mkdir -p "$CG_DIR"
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    curl -fsSL -o "$TMP/cg.tar.gz" \
        "https://galaxy.ansible.com/api/v3/plugin/ansible/content/published/collections/artifacts/community-general-${COMMUNITY_GENERAL_VERSION}.tar.gz"
    tar -xzf "$TMP/cg.tar.gz" -C "$CG_DIR"
fi
echo "==> community.general $COMMUNITY_GENERAL_VERSION at $CG_DIR"

TC_DIR="$ENV_DIR/collections/ansible_collections/adoc_test/testcoll"
mkdir -p "$(dirname "$TC_DIR")"
rm -rf "$TC_DIR"
cp -r test/fixtures/testcoll "$TC_DIR"
echo "==> test collection at $TC_DIR"
echo "environment ready under $ENV_DIR/"
