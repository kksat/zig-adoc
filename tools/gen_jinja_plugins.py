#!/usr/bin/env python3
"""Generate src/jinja_data.json: the Jinja2 builtin filter/test plugin names
and short descriptions that `ansible-doc --metadata-dump` synthesizes stub
docs for (`ansible._internal._templating._jinja_plugins`).

Vendored per ansible-core release; run under the pinned comparison
environment (tools/setup-compare-env.sh) so the data matches the version
the comparison harness checks against. The descriptions come from the
docstrings of the jinja2 package that pinned ansible-core depends on.
"""
import json

from ansible._internal._templating import _jinja_plugins


def main() -> None:
    data = {
        t: _jinja_plugins.get_jinja_builtin_plugin_descriptions(t)
        for t in ("filter", "test")
    }
    with open("src/jinja_data.json", "w") as f:
        json.dump(data, f, sort_keys=True)
    print(f"wrote src/jinja_data.json: {len(data['filter'])} filters, {len(data['test'])} tests")


if __name__ == "__main__":
    main()
