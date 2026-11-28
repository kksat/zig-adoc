from __future__ import annotations


class ModuleDocFragment(object):

    DOCUMENTATION = r'''
options: {}
attributes:
  check_mode:
    description: Can run in check_mode and return changed status prediction.
    support: full
notes:
  - A note from the fragment.
'''

    EXTRA_VAR = r'''
options:
  extra_opt:
    description: An option added by the fragment var.
    type: str
'''
