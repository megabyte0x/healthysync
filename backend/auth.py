"""Bearer-token authentication for the HealthSync backend.

Three kinds of caller exist. The self-hosted owner sends `API_TOKEN` and may do everything.
A hosted device sends its workspace's ingest token and may only upload. An agent sends its
workspace's agent token and may only read. Tokens are stored as HMAC hashes, never in clear.
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import secrets

from fastapi import HTTPException, status
from sqlalchemy import select, update
from sqlalchemy.orm import Session

from .config import Settings
from .models import AccessTokenRecord, WorkspaceRecord
from .tokens import token_hash


@dataclass(frozen=True)
class AuthContext:
    workspace_id: str
    token_kind: str
    self_hosted: bool = False


BEARER_PREFIX = "Bearer "
# The token kinds stored in `access_tokens.kind`; the database checks the same set.
TOKEN_KIND_INGEST = "ingest"
TOKEN_KIND_AGENT_READ = "agent_read"


def missing_bearer_token_error() -> HTTPException:
    return HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Missing bearer token")


def invalid_bearer_token_error() -> HTTPException:
    return HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Invalid bearer token")


def bearer_token(authorization: str | None) -> str:
    # The header is untrusted input, so a malformed one is a 401, never an assertion.
    if authorization is None:
        raise missing_bearer_token_error()
    if not authorization.startswith(BEARER_PREFIX):
        raise missing_bearer_token_error()
    token = authorization.removeprefix(BEARER_PREFIX).strip()
    if not token:
        raise missing_bearer_token_error()
    assert token == token.strip()
    return token


def resolve_sync_auth(db: Session, settings: Settings, authorization: str | None) -> AuthContext:
    token = bearer_token(authorization)
    assert token, "bearer_token never returns an empty token."
    # Compare in constant time so that response timing does not leak the token.
    if secrets.compare_digest(token.encode("utf-8"), settings.api_token.encode("utf-8")):
        return AuthContext(
            workspace_id=settings.self_hosted_workspace_id,
            token_kind="self_hosted",
            self_hosted=True,
        )
    context = resolve_access_token(db, settings, token, expected_kind=TOKEN_KIND_INGEST)
    assert not context.self_hosted
    return context


def resolve_agent_auth(db: Session, settings: Settings, authorization: str | None) -> AuthContext:
    token = bearer_token(authorization)
    assert token, "bearer_token never returns an empty token."
    context = resolve_access_token(db, settings, token, expected_kind=TOKEN_KIND_AGENT_READ)
    assert not context.self_hosted
    return context


def resolve_access_token(
    db: Session,
    settings: Settings,
    token: str,
    *,
    expected_kind: str,
) -> AuthContext:
    assert expected_kind in (TOKEN_KIND_INGEST, TOKEN_KIND_AGENT_READ)
    candidate_hash = token_hash(token, settings.token_hash_secret)
    query = select(AccessTokenRecord).where(
        AccessTokenRecord.token_hash == candidate_hash,
        AccessTokenRecord.kind == expected_kind,
        AccessTokenRecord.revoked_at.is_(None),
    )
    if expected_kind == TOKEN_KIND_INGEST:
        # Uploads lock their workspace first, so that a concurrent reset cannot interleave.
        workspace_id = db.scalar(query.with_only_columns(AccessTokenRecord.workspace_id))
        if workspace_id is None:
            raise invalid_bearer_token_error()
        if not _lock_workspace(db, workspace_id):
            raise invalid_bearer_token_error()
        query = query.where(AccessTokenRecord.workspace_id == workspace_id).with_for_update()

    record = db.scalar(query)
    if record is None:
        raise invalid_bearer_token_error()

    record.last_used_at = datetime.now(timezone.utc)
    if expected_kind == TOKEN_KIND_INGEST:
        # Keep the workspace lock until the mutation commits; reset also deletes this token.
        db.flush()
    else:
        db.commit()
    return AuthContext(workspace_id=record.workspace_id, token_kind=record.kind)


def _lock_workspace(db: Session, workspace_id: str) -> bool:
    """Take the workspace row's write lock and return whether the workspace exists."""
    if db.get_bind().dialect.name == "sqlite":
        # Start with a write, not a read snapshot: SQLite has no row-level locks.
        db.rollback()
        # A no-op update takes SQLite's database write lock for the rest of the transaction.
        result = db.execute(
            update(WorkspaceRecord)
            .where(WorkspaceRecord.id == workspace_id)
            .values(label=WorkspaceRecord.label)
        )
        return result.rowcount == 1
    locked_workspace_id = db.scalar(
        select(WorkspaceRecord.id).where(WorkspaceRecord.id == workspace_id).with_for_update()
    )
    return locked_workspace_id is not None
