from __future__ import annotations

DOCUMENTATION = r'''
---
module: fraguser
short_description: Uses fragment variables
description:
  - Pulls in the base fragment and the EXTRA_VAR fragment var.
extends_documentation_fragment:
  - adoc_test.testcoll.base
  - adoc_test.testcoll.base.extra_var
options:
  own:
    description: Own option.
    type: str
'''
