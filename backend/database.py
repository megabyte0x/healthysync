"""Database engine and session construction for the HealthSync backend."""

from __future__ import annotations

from collections.abc import Iterator

from sqlalchemy import create_engine
from sqlalchemy.engine import Engine
from sqlalchemy.orm import Session, sessionmaker


def create_engine_for_url(database_url: str) -> Engine:
    assert database_url, "Settings require DATABASE_URL before an engine is created."
    connect_args: dict[str, object] = {}
    if database_url.startswith("sqlite"):
        # FastAPI serves a request's dependencies on worker threads, so one SQLite connection
        # is used from more than one thread; each session still uses it from one at a time.
        connect_args = {"check_same_thread": False}
    # Pre-ping replaces connections that the database closed while they sat idle in the pool.
    return create_engine(database_url, connect_args=connect_args, pool_pre_ping=True)


def create_session_factory(engine: Engine) -> sessionmaker[Session]:
    # Writers flush explicitly, because the models have no relationship() to order inserts.
    # Objects stay readable after commit, so a response can be built from them.
    return sessionmaker(bind=engine, autoflush=False, expire_on_commit=False)


def session_scope(session_factory: sessionmaker[Session]) -> Iterator[Session]:
    session = session_factory()
    try:
        yield session
    finally:
        session.close()
