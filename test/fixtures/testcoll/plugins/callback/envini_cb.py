from __future__ import annotations

DOCUMENTATION = r"""
name: envini_cb
type: stdout
short_description: Callback with deprecated option
description:
  - Has a deprecated option.
version_added: "1.0.0"
options:
  format:
    description: Format.
    type: str
    default: json
    deprecated:
      why: Renamed.
      version: 3.0.0
      alternative: result_format
"""


class CallbackModule(object):
    pass
