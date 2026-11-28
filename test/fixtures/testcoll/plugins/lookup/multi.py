from __future__ import annotations

DOCUMENTATION = r"""
name: multi
author:
  - someone
version_added: "1.0.0"
short_description: A lookup plugin
description:
  - Looks things up.
options:
  _terms:
    description: Terms.
    type: list
    elements: string
    required: true
"""

EXAMPLES = r"""
- name: Lookup
  debug:
    msg: "{{ lookup('adoc_test.testcoll.multi', 'a') }}"
"""

RETURN = r"""
_raw:
  description: Raw results.
  type: list
  elements: string
"""

from ansible.plugins.lookup import LookupBase


class LookupModule(LookupBase):

    def run(self, terms, variables=None, **kwargs):
        return terms
