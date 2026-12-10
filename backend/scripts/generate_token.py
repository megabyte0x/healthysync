"""Print a random secret for API_TOKEN or TOKEN_HASH_SECRET.

Run it as `python3 -m backend.scripts.generate_token`. It imports nothing from the backend, so it
works before the backend's dependencies are installed.
"""

from __future__ import annotations

import secrets

# 32 random bytes give 256 bits of entropy, encoded as 43 URL-safe characters.
SECRET_RANDOM_BYTES = 32
SECRET_LENGTH = 43


def main() -> None:
    secret = secrets.token_urlsafe(SECRET_RANDOM_BYTES)
    assert len(secret) == SECRET_LENGTH
    print(secret)


if __name__ == "__main__":
    main()
