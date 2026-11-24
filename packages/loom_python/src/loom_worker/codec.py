"""Payload encryption: an AES-256-GCM codec the SDK applies to values it sends Loom
(step inputs and results, outputs, child inputs, stream data) and to values it reads
back, so Loom stores and serves only ciphertext. The format is shared with the
JavaScript and Go SDKs::

    {"loom:encrypted": {"v": 1, "alg": "A256GCM", "kid": ..., "iv": ..., "data": ...}}

Encryption is deterministic: the IV is an HMAC of the plaintext under a key derived
from the master key, so a value encrypts the same on every attempt (Loom compares a
step's input across attempts) and equal values look equal. Keys are 32 bytes, named
by ``kid`` for rotation. ``AesGcmCodec`` needs the ``cryptography`` package
(``pip install "loom-worker[encryption]"``).
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
from typing import Any, Dict, Union

MARK = "loom:encrypted"


def is_encrypted(value: Any) -> bool:
    return isinstance(value, dict) and len(value) == 1 and isinstance(value.get(MARK), dict)


def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def _unb64(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def _dumps(value: Any) -> bytes:
    # Compact like JSON.stringify, so the SDKs produce the same bytes.
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


class PlainCodec:
    """Leaves values unchanged (the default)."""

    def encode(self, value: Any) -> Any:
        return value

    def decode(self, value: Any) -> Any:
        return value


class AesGcmCodec:
    """AES-256-GCM codec. ``keys`` maps key IDs to 32-byte keys (bytes or base64url);
    ``current`` names the key new values are encrypted with."""

    def __init__(self, keys: Dict[str, Union[bytes, str]], current: str):
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # optional dependency

        if current not in keys:
            raise ValueError("current must name one of keys")
        self.current = current
        self._keys = {}
        for kid, key in keys.items():
            raw = _unb64(key) if isinstance(key, str) else bytes(key)
            if len(raw) != 32:
                raise ValueError("encryption keys are 32 bytes")
            enc = hmac.new(raw, b"loom:enc:v1", hashlib.sha256).digest()
            iv = hmac.new(raw, b"loom:iv:v1", hashlib.sha256).digest()
            self._keys[kid] = (AESGCM(enc), iv)

    def encode(self, value: Any) -> Any:
        if value is None or is_encrypted(value):
            return value
        plain = _dumps(value)
        aead, iv_key = self._keys[self.current]
        iv = hmac.new(iv_key, plain, hashlib.sha256).digest()[:12]
        return {MARK: {"v": 1, "alg": "A256GCM", "kid": self.current, "iv": _b64(iv),
                       "data": _b64(aead.encrypt(iv, plain, None))}}

    def decode(self, value: Any) -> Any:
        """Decrypt every envelope inside ``value``; plaintext passes through."""
        if is_encrypted(value):
            e = value[MARK]
            if e.get("v") != 1 or e.get("alg") != "A256GCM":
                raise ValueError(f"unsupported encryption {e.get('alg')} v{e.get('v')}")
            if e.get("kid") not in self._keys:
                raise ValueError(f"no key for kid {e.get('kid')}")
            aead, _ = self._keys[e["kid"]]
            return json.loads(aead.decrypt(_unb64(e["iv"]), _unb64(e["data"]), None))
        if isinstance(value, list):
            return [self.decode(v) for v in value]
        if isinstance(value, dict):
            return {k: self.decode(v) for k, v in value.items()}
        return value
