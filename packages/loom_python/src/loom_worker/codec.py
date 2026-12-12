# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Payload codecs. Encryption: an AES-256-GCM codec the SDK applies to values it sends Loom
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


# Large payloads: values bigger than a threshold are kept in storage you provide
# and Loom holds only a reference, shared with the JavaScript and Go SDKs::
#
#     {"loom:offloaded": {"v": 1, "sha256": <hex of the stored bytes>, "size": n}}
#
# The stored bytes are the value's JSON with sorted keys, so a value always maps
# to the same reference (Loom compares a step's input across attempts).
OFFLOADED = "loom:offloaded"


def is_offloaded(value: Any) -> bool:
    return isinstance(value, dict) and len(value) == 1 and isinstance(value.get(OFFLOADED), dict)


class FileBlobStore:
    """Offloaded values as files named by their SHA-256 in ``directory`` (a local
    or shared filesystem), written atomically."""

    def __init__(self, directory: str):
        import os
        self.directory = directory
        os.makedirs(directory, exist_ok=True)

    def _path(self, key: str) -> str:
        import os
        if len(key) != 64 or any(c not in "0123456789abcdef" for c in key):
            raise ValueError("blob keys are SHA-256 hex digests")
        return os.path.join(self.directory, key)

    def put(self, key: str, data: bytes) -> None:
        import os
        import tempfile
        path = self._path(key)
        if os.path.exists(path):
            return
        fd, tmp = tempfile.mkstemp(dir=self.directory, prefix=".blob-")
        try:
            with os.fdopen(fd, "wb") as out:
                out.write(data)
            os.replace(tmp, path)
        except BaseException:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def get(self, key: str) -> bytes:
        with open(self._path(key), "rb") as blob:
            return blob.read()


class OffloadingCodec:
    """Keeps values larger than ``threshold_bytes`` of JSON (default 16 KiB) in
    ``store`` and sends Loom a small reference in their place; values read back are
    fetched, checked against their SHA-256 and returned whole. ``store`` has
    ``put(key, data)`` and ``get(key) -> bytes`` (``FileBlobStore``, or a few lines
    around an S3 or GCS client). ``inner``, such as ``AesGcmCodec``, encodes first,
    so with encryption the store holds only ciphertext."""

    def __init__(self, store: Any, threshold_bytes: int = 16_384, inner: Any = None, cache_entries: int = 64):
        if threshold_bytes < 256:
            raise ValueError("threshold_bytes is at least 256")
        self.store = store
        self.threshold_bytes = threshold_bytes
        self.inner = inner
        self._cache: Dict[str, Any] = {}
        self._cache_entries = cache_entries

    def encode(self, value: Any) -> Any:
        if value is None or is_offloaded(value):
            return value
        encoded = self.inner.encode(value) if self.inner else value
        data = json.dumps(encoded, separators=(",", ":"), ensure_ascii=False, sort_keys=True).encode()
        if len(data) <= self.threshold_bytes:
            return encoded
        key = hashlib.sha256(data).hexdigest()
        self.store.put(key, data)
        # Reading it back right away (a step's recorded result) needs no fetch.
        self._remember(key, json.loads(data))
        return {OFFLOADED: {"v": 1, "sha256": key, "size": len(data)}}

    def decode(self, value: Any) -> Any:
        """Fetch every offloaded value inside ``value``, then decode with ``inner``."""
        resolved = self._resolve(value)
        return self._resolve(self.inner.decode(resolved)) if self.inner else resolved

    def _resolve(self, value: Any) -> Any:
        if is_offloaded(value):
            return self._resolve(self._fetch(value[OFFLOADED]))
        if isinstance(value, list):
            return [self._resolve(v) for v in value]
        if isinstance(value, dict):
            return {k: self._resolve(v) for k, v in value.items()}
        return value

    def _fetch(self, ref: Dict[str, Any]) -> Any:
        key = ref.get("sha256")
        if ref.get("v") != 1 or not isinstance(key, str):
            raise ValueError(f"unsupported offloaded value {ref!r}")
        if key in self._cache:
            return self._cache[key]
        data = self.store.get(key)
        if hashlib.sha256(data).hexdigest() != key or len(data) != ref.get("size"):
            raise ValueError(f"offloaded value {key} does not match its digest")
        value = json.loads(data)
        self._remember(key, value)
        return value

    def _remember(self, key: str, value: Any) -> None:
        self._cache.pop(key, None)
        if len(self._cache) >= self._cache_entries:
            self._cache.pop(next(iter(self._cache)), None)
        self._cache[key] = value
