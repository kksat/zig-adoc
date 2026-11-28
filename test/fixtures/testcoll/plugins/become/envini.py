from __future__ import annotations

DOCUMENTATION = r"""
name: envini
short_description: Become plugin with env/ini specifiers
description:
  - Exercises the option-specifier decoration path.
version_added: "1.0.0"
options:
  become_exe:
    description: Executable path.
    type: string
    ini:
      - section: privilege_escalation
        key: become_exe
    env:
      - name: ANSIBLE_BECOME_EXE
        version_added: 1.9.0
    vars:
      - name: ansible_become_exe
"""


class BecomeModule(object):

    def run(self):
        pass
