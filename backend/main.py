"""The ASGI entry point: `uvicorn backend.main:app` serves the backend from the environment."""

from __future__ import annotations

from .app import create_app

app = create_app()
