from __future__ import annotations

DOCUMENTATION = r'''
---
module: oldmeta
short_description: Old-style metadata
description:
  - Has an ANSIBLE_METADATA dict.
options:
  a:
    description: A.
    type: str
'''

RETURN = r'''
out:
  description: Out.
  type: str
'''

ANSIBLE_METADATA = {'status': ['preview'], 'version': '1.0'}
