#!/usr/bin/env python3
"""Structural schema conformance; native graph checks are tested by the SDK suite."""
import copy
import json
from pathlib import Path
from jsonschema import Draft202012Validator

ROOT = Path(__file__).resolve().parents[1]
schema = json.loads((ROOT / 'packages/loom_authoring/priv/definition.schema.json').read_text())
Draft202012Validator.check_schema(schema)
validator = Draft202012Validator(schema)
for profile in ['coding', 'document', 'agentic']:
    source = json.loads((ROOT / f'packages/loom_authoring/priv/templates/{profile}/workflow.json').read_text())
    validator.validate(source)
    for mutate in [lambda d: d.update(schema_version=2),
                   lambda d: d.update(private_option=True),
                   lambda d: d['limits'].update(max_steps=0),
                   lambda d: d['steps'][0].update(kind='unknown'),
                   lambda d: d['steps'][0].pop('dependencies')]:
        invalid = copy.deepcopy(source)
        mutate(invalid)
        assert list(validator.iter_errors(invalid)), invalid
print('Authoring JSON Schema: 3 valid templates and 15 invalid structural variants passed')
