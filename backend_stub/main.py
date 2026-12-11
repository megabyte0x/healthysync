"""A throwaway upload endpoint for testing the app without a database.

It accepts any bearer token, counts the records in a sync payload and logs one line. It keeps no
state and is never deployed; the real backend lives in `backend/`.
"""

from __future__ import annotations

from typing import Any

from fastapi import FastAPI, Header, HTTPException, Request

app = FastAPI(title="HealthSync backend stub")


@app.post("/api/apple-health/sync")
async def apple_health_sync(
    request: Request,
    authorization: str | None = Header(default=None),
) -> dict[str, Any]:
    # The header is untrusted input, so a malformed one is a 401, never an assertion.
    if not authorization:
        raise HTTPException(status_code=401, detail="Missing bearer token")
    if not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="Missing bearer token")

    payload = await request.json()
    metrics = payload.get("metrics") or []
    workouts = payload.get("workouts") or []
    received = len(metrics) + len(workouts)

    print(
        "accepted apple health sync "
        f"device_id={payload.get('device_id', 'unknown')} "
        f"export_id={payload.get('export_id', 'unknown')} "
        f"metrics={len(metrics)} workouts={len(workouts)}"
    )

    assert received >= 0
    return {"ok": True, "received": received, "duplicates": 0}
