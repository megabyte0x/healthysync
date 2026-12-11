"""Token generation and hashing.

Tokens are stored only as HMAC-SHA256 hashes keyed by `TOKEN_HASH_SECRET`, so a leaked
database does not leak usable tokens.
"""

from __future__ import annotations

import hashlib
import hmac
import secrets

# 32 random bytes give 256 bits of entropy, encoded as 43 URL-safe characters.
TOKEN_RANDOM_BYTES = 32
# A hex SHA-256 digest, which is the width of `access_tokens.token_hash`.
TOKEN_HASH_LENGTH = 64


def generate_token(prefix: str) -> str:
    assert prefix, "Every token kind has a prefix that names it."
    assert not prefix.endswith("_"), "The separator is added here."
    token = f"{prefix}_{secrets.token_urlsafe(TOKEN_RANDOM_BYTES)}"
    assert token.startswith(f"{prefix}_")
    return token


def token_hash(token: str, secret: str) -> str:
    assert secret, "Settings require TOKEN_HASH_SECRET before tokens are hashed."
    digest = hmac.new(secret.encode("utf-8"), token.encode("utf-8"), hashlib.sha256).hexdigest()
    assert len(digest) == TOKEN_HASH_LENGTH
    return digest


def token_hash_matches(token: str, stored_hash: str, secret: str) -> bool:
    candidate = token_hash(token, secret)
    # Compare in constant time so that response timing does not leak the stored hash.
    return hmac.compare_digest(candidate.encode("utf-8"), stored_hash.encode("utf-8"))
