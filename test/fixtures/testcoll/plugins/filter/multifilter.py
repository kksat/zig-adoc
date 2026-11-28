from __future__ import annotations

DOCUMENTATION = r"""
name: first_filter
version_added: "1.0.0"
short_description: First of two filters in this file
description:
  - Filters can share a file.
options:
  _input:
    description: The input.
    type: any
    required: true
"""

DOCUMENTATION = "name: first_filter\nshort_description: replaced by the last assignment\n"


class FilterModule(object):

    def filters(self):
        return {
            'first_filter': first_filter,
            'second_filter': second_filter,
        }


def first_filter(value):
    return value


def second_filter(value):
    return value
