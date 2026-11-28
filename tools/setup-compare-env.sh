#!/usr/bin/env bash
# Build the pinned comparison environment under .compare-env/:
#   venv/          ansible-core pinned to ANSIBLE_CORE_VERSION
#   collections/   community.general (pinned) + the adoc_test test collection
set -euo pipefail
cd "$(dirname "$0")/.."

ANSIBLE_CORE_VERSION="${ANSIBLE_CORE_VERSION:-2.18.20}"
COMMUNITY_GENERAL_VERSION="${COMMUNITY_GENERAL_VERSION:-11.4.0}"
# ansible-core 2.18 supports 3.11-3.13; prefer an explicitly supported python.
PYTHON_BIN="${PYTHON_BIN:-$(command -v python3.12 || command -v python3.11 || command -v python3)}"
ENV_DIR=".compare-env"

mkdir -p "$ENV_DIR"

if [[ ! -x "$ENV_DIR/venv/bin/ansible-doc" ]]; then
    echo "==> creating venv with ansible-core==$ANSIBLE_CORE_VERSION ($PYTHON_BIN)"
    "$PYTHON_BIN" -m venv "$ENV_DIR/venv"
    "$ENV_DIR/venv/bin/pip" install --quiet "ansible-core==$ANSIBLE_CORE_VERSION"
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
