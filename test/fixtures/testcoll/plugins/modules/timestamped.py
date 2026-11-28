from __future__ import annotations

DOCUMENTATION = r'''
---
module: timestamped
short_description: Contains an unquoted date
description:
  - The date below becomes a datetime and cannot be JSON serialized.
options:
  since:
    description: A date.
    type: str
    default: 2021-01-02
'''
