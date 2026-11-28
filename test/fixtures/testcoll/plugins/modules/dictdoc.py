from __future__ import annotations

DOCUMENTATION = {
    'module': 'dictdoc',
    'short_description': 'Documented via a dict literal',
    'description': ['Uses the ast.literal_eval path.'],
    'options': {
        'key': {'description': 'A key.', 'type': 'str', 'required': True},
    },
}
