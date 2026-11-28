#!/usr/bin/env python3
"""Generate src/keywords_data.yml: the exact `keyword` section of
`ansible-doc --metadata-dump` for the ansible-core this script runs under.

Vendored per ansible-core release; the comparison harness pins the core
version so the vendored data matches byte-for-byte.
"""
import json
import sys
from ansible.cli.doc import DocCLI, PB_OBJECTS, PB_LOADED
from ansible.module_utils.common.json import json_dump


def main() -> None:
    names = DocCLI._list_keywords()
    data = DocCLI._get_keywords_docs(names.keys())
    # JSON is valid YAML (flow style) and the runtime parser reads it.
    with open("src/keywords_data.json", "w") as f:
        f.write(json.dumps(data, sort_keys=True))
    print(f"wrote src/keywords_data.json with {len(data)} keywords")


if __name__ == "__main__":
    main()
