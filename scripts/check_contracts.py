#!/usr/bin/env python3
"""Check bundled JSON Schemas and fixture expectations offline (requires jsonschema)."""
import json
from pathlib import Path
from jsonschema import Draft202012Validator
from referencing import Registry, Resource

ROOT = Path(__file__).resolve().parent.parent


def strict_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def read(path):
    return json.loads(path.read_text(), object_pairs_hook=strict_object)


def check():
    schemas = {}
    registry = Registry()
    for path in sorted((ROOT / "contracts").glob("*.schema.json")):
        schema = read(path)
        Draft202012Validator.check_schema(schema)
        name = path.name.removesuffix(".v1.schema.json")
        schemas[name] = schema
        uri = schema.get("$id", "https://loom.local/contracts/" + path.name)
        registry = registry.with_resource(uri, Resource.from_contents(schema))
    fixtures = ROOT / "test/fixtures/contracts"
    cases = read(fixtures / "manifest.json")
    listed = {case["file"] for case in cases}
    actual = {p.name for p in fixtures.glob("*.json") if p.name != "manifest.json"}
    if listed != actual or len(listed) != len(cases):
        raise AssertionError("fixture manifest is incomplete or has duplicate entries")
    for case in cases:
        validator = Draft202012Validator(schemas[case["contract"]], registry=registry)
        errors = list(validator.iter_errors(read(fixtures / case["file"])))
        if (not errors) != case["schema_valid"]:
            details = "; ".join(error.message for error in errors[:3])
            raise AssertionError(f"{case['file']}: unexpected schema result: {details}")
    # The live admission profile remains deliberately smaller than the full contract.
    admission = Draft202012Validator(schemas["plan-admission"], registry=registry)
    admission.validate(read(ROOT / "examples/plans/smoke.json"))
    if admission.is_valid(read(fixtures / "plan-valid.json")):
        raise AssertionError("full contract was accidentally accepted by the admission profile")
    print(f"Contract schemas passed: {len(schemas)} schemas, {len(cases)} fixtures; admission profile preserved.")


if __name__ == "__main__":
    check()
