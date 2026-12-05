"""Proxy coach's streamd through the Rated API.

streamd listens on the machine and is not reachable from the phone. The
existing Tailscale Funnel already forwards to this API, so playback URLs
are rewritten onto that public host.
"""

import httpx
from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import StreamingResponse

STREAMD = "http://100.83.52.15:8021"
# Funnel in front of this API. See tailmapping: queensborough-4 → 127.0.0.1:8010.
PUBLIC_BASE = "https://queensborough-4.tail70b2c1.ts.net:8443"

router = APIRouter()


def _public(payload: dict) -> dict:
    if payload.get("status") == "ready" and payload.get("id"):
        payload["url"] = f"{PUBLIC_BASE}/stream-files/{payload['id']}"
    return payload


def _hash(info_hash: str) -> str:
    value = info_hash.strip().lower()
    if len(value) != 40 or any(c not in "0123456789abcdef" for c in value):
        raise HTTPException(status_code=400, detail="info_hash must be 40 hex chars")
    return value


@router.post("/streams")
async def open_stream(request: Request):
    body = await request.body()
    async with httpx.AsyncClient(timeout=30) as client:
        resp = await client.post(
            f"{STREAMD}/streams",
            content=body,
            headers={"Content-Type": request.headers.get("content-type", "application/json")},
        )
    return _public(resp.json())


@router.get("/streams/{info_hash}")
async def stream_status(info_hash: str):
    info_hash = _hash(info_hash)
    async with httpx.AsyncClient(timeout=15) as client:
        resp = await client.get(f"{STREAMD}/streams/{info_hash}")
    return _public(resp.json())


@router.api_route("/stream-files/{info_hash}", methods=["GET", "HEAD"])
async def stream_file(info_hash: str, request: Request):
    info_hash = _hash(info_hash)
    headers = {}
    if request.headers.get("range"):
        headers["Range"] = request.headers["range"]
    client = httpx.AsyncClient(timeout=None)
    upstream = await client.send(
        client.build_request(request.method, f"{STREAMD}/files/{info_hash}", headers=headers),
        stream=True,
    )
    passthrough = {
        key: upstream.headers[key]
        for key in ("content-type", "content-length", "content-range", "accept-ranges")
        if key in upstream.headers
    }

    async def chunks():
        try:
            async for chunk in upstream.aiter_bytes(256 * 1024):
                yield chunk
        finally:
            await upstream.aclose()
            await client.aclose()

    return StreamingResponse(chunks(), status_code=upstream.status_code, headers=passthrough)
