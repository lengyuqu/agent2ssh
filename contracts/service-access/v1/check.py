"""Static checks of the service access design. Does not test runtime behavior."""

import json
from pathlib import Path

import yaml
from jsonschema import Draft202012Validator as Validator


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read(name):
    return json.loads((HERE / name).read_text(encoding="utf-8"))


def check_vectors(validator, vectors):
    ids = set()
    accepted = 0
    for case in vectors["cases"]:
        key = case["id"]
        require(key not in ids, f"Duplicate case: {key}")
        ids.add(key)
        typed = validator.evolve(schema={"$ref": "#/$defs/" + case["model"]})
        for check in (validator, typed):
            require(check.is_valid(case["data"]) == case["schema_valid"],
                    f"{key}: schema classification differs")
        if case["schema_valid"]:
            accepted += 1
            require(case["decision"] != "invalid", f"{key}: invalid decision")
        else:
            require(case["decision"] == "invalid", f"{key}: invalid case accepted")
    print(f"Vectors: {accepted} structurally valid, {len(ids) - accepted} invalid")


def check_paths(api, operation, prefix):
    op = operation["id"]
    method = operation["method"]
    stream = method in ("WS", "SSE")
    verb = "get" if stream else method.lower()
    gateway = prefix + (operation["registered_suffix"] if stream else "/{operation}")
    for path in (operation["local_path"], operation["peer_path"], gateway):
        require(verb in api.get(path, {}), f"{op}: undocumented {verb} {path}")
    # The OpenAPI wildcard alone cannot prove runtime allow-list membership.
    for key in ("registered_suffix", "peer_path"):
        path = operation[key]
        if op == "inventory.list" and key == "peer_path":
            require(path == "/remote-workflow/access" and "get" in api["/hosts"],
                    "Incorrect peer inventory mapping")
            continue
        require(path.startswith("/") and not path.startswith(("//", "/daemons/", "/remote-workflow/")),
                f"{op}: invalid downstream path {path}")


def check_operations(validator, catalog, vectors):
    operations = catalog["operations"]
    names = [op["id"] for op in operations]
    require(len(names) == len(set(names)), "Duplicate operation ID")
    require(names == validator.schema["$defs"]["Operation"]["enum"], "Operation ID drift")
    require({op["id"] for op in operations if op["required_clients"] == "all"}
            == {"inventory.list", "exec.run"}, "Four-client minimum changed")
    api = yaml.safe_load((ROOT / "docs/api.yaml").read_text(encoding="utf-8"))["paths"]
    template = next(c["data"] for c in vectors["cases"] if c["id"] == "mac-exec")
    count = 0
    for op in operations:
        check_paths(api, op, catalog["prefix"])
        require(op["required_clients"] in ("all", "native"), "Unknown client group")
        require(op["host_input"] in ("none", "one", "many"), "Unknown host cardinality")
        for n in range(3):
            ctx = dict(template, operation=op["id"], hosts=["db", "web"][:n])
            if op["resource"]:
                ctx["resource"] = {"kind": op["resource"], "id": ctx["call_id"]}
            expected = {"none": n == 0, "one": n == 1, "many": n >= 1}[op["host_input"]]
            require(validator.is_valid(ctx) == expected, f"{op['id']}: host count {n}")
            if expected:
                if op["resource"]:
                    del ctx["resource"]
                else:
                    ctx["resource"] = {"kind": "task", "id": "unexpected"}
                require(not validator.is_valid(ctx), f"{op['id']}: resource check missing")
            count += 1
    print(f"Operations: {len(names)} mapped, {count} host combinations checked")


def main():
    schema = read("model.schema.json")
    vectors = read("vectors.json")
    catalog = read("operations.json")
    require(catalog["version"] == vectors["version"] == 1, "Contract version mismatch")
    Validator.check_schema(schema)
    validator = Validator(schema, format_checker=Validator.FORMAT_CHECKER)
    check_vectors(validator, vectors)
    check_operations(validator, catalog, vectors)
    print("Static checks only. Semantic decisions and live endpoints require separate tests.")


if __name__ == "__main__":
    main()
