"""Business assertions over API observations and protocol fixture facts."""
from base64 import b64encode
from hashlib import sha256


class ObservationMismatch(AssertionError):
    """An independent observation did not match a scenario expectation."""


def expect_inventory(actual, expected):
    if actual != expected:
        missing = sorted(set(expected) - set(actual))
        extra = sorted(set(actual) - set(expected))
        changed = sorted(name for name in set(actual) & set(expected) if actual[name] != expected[name])
        raise ObservationMismatch(f"inventory differs: missing={missing} extra={extra} changed={changed}")


def expect_auth(actual, expected):
    if actual != expected:
        raise ObservationMismatch("credential used for the wrong account or authentication purpose")


def expect_outcome(receipt, expected, verified):
    remote = receipt["remote"]["status"]
    if receipt["status"] != expected or (remote in {"verified_head", "verified_backup"}) != verified:
        raise ObservationMismatch(f"receipt has {receipt['status']}/{remote}, expected {expected}, verified={verified}")


class Secrets:
    def __init__(self):
        self.markers = {}

    def remember(self, name, value):
        raw = value.encode() if isinstance(value, str) else value
        self.markers[name] = (raw, b64encode(raw))
        return value

    def check(self, surface, data):
        for name, variants in self.markers.items():
            if any(variant in data for variant in variants):
                raise ObservationMismatch(f"synthetic {name} exposed by {surface}")


def snapshot(directory, names):
    return {name: sha256(path.read_bytes()).digest() for name in names
            if (path := directory / name).is_file()}
