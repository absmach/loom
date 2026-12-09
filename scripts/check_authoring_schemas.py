#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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
# Placement labels are typed: at most 16 pairs of non-empty strings.
source = json.loads((ROOT / 'packages/loom_authoring/priv/templates/agentic/workflow.json').read_text())
step = next(s for s in source['steps'] if s['kind'] == 'operation')
step['placement'] = {'require': {'gpu': 'a100'}, 'prefer': {'zone': 'eu-1'}}
validator.validate(source)
for labels in [{'gpu': 1}, {'': 'x'}, {'gpu': ''}, {f'k{i}': 'v' for i in range(17)}]:
    invalid = copy.deepcopy(source)
    next(s for s in invalid['steps'] if s['kind'] == 'operation')['placement'] = {'require': labels}
    assert list(validator.iter_errors(invalid)), labels
print('Authoring JSON Schema: 3 valid templates, 15 invalid structural variants and 4 invalid placements passed')
