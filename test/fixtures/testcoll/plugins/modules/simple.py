#!/usr/bin/python
from __future__ import annotations

DOCUMENTATION = r'''
---
module: simple
short_description: A simple test module
description:
  - Longer description with C(markup) and O(option) refs.
  - Second paragraph.
version_added: 1.0.0
author:
  - Someone (@someone)
notes:
  - Another note.
requirements:
  - nothing
options:
  name:
    description:
      - Name of the thing.
      - B(Required) together with O(path).
    type: str
    aliases: [label]
  path:
    description: A path.
    type: path
    required: true
    default: /tmp
  count:
    description: A count.
    type: int
    version_added: 1.1.0
  mode:
    description:
      - Nested suboptions.
    type: dict
    suboptions:
      level:
        description: Level.
        type: int
        choices: [1, 2, 3]
      deep:
        type: dict
        suboptions:
          flag:
            description: Deeply nested flag.
            type: bool
  deprecated_opt:
    description: A deprecated option.
    type: str
    deprecated:
      removed_in: 3.0.0
      why: No longer needed.
      alternative: Use O(count) instead.
attributes:
  check_mode:
    support: full
  platform:
    platforms:
      - all
seealso:
  - module: adoc_test.testcoll.with_action
  - name: Ansible docs
    link: https://docs.ansible.com
    description: The docs.
'''

EXAMPLES = r'''
- name: Use simple
  adoc_test.testcoll.simple:
    name: thing
    path: /etc/thing
'''

RETURN = r'''
thing:
  description: The thing.
  returned: always
  type: str
  sample: abc123
nested:
  description: Nested return.
  returned: success
  type: dict
  contains:
    inner:
      description: Inner value.
      type: str
      version_added: 1.1.0
'''

ANSIBLE_METADATA = {'status': ['stableinterface'], 'supported_by': 'core'}
