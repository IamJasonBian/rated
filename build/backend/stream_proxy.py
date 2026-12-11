"""Proxy coach's streamd through the Rated API.

Control-plane (POST/GET /streams) stays on the Funnel API so the phone can
reach it. Playback URLs point at streamd on the Tailscale IP — Funnel
/stream-files is too slow for 1080p (often <1 MB/s vs ~70 MB/s on-box).
"""

import httpx
from fastapi import APIRouter, HTTPException, Request, Response
from fastapi.responses import JSONResponse, StreamingResponse

STREAMD = "http://100.83.52.15:8021"
# Funnel in front of this API. See tailmapping: queensborough-4 → 127.0.0.1:8010.
PUBLIC_BASE = "https://queensborough-4.tail70b2c1.ts.net:8443"
# Media bytes: direct streamd on the tailnet (not Funnel).
PLAY_BASE = STREAMD

router = APIRouter()


def _public(payload: dict) -> dict:
    if payload.get("status") == "ready" and payload.get("id"):
        payload["url"] = f"{PLAY_BASE}/files/{payload['id']}"
    return payload


def _hash(info_hash: str) -> str:
    value = info_hash.strip().lower()
    if len(value) != 40 or any(c not in "0123456789abcdef" for c in value):
        raise HTTPException(status_code=400, detail="info_hash must be 40 hex chars")
    return value


def _upstream_json(resp: httpx.Response) -> Response:
    """Pass through streamd status codes; rewrite ready URLs when JSON."""
    try:
        payload = resp.json()
    except ValueError:
        return Response(content=resp.content, status_code=resp.status_code, media_type="application/json")
    if isinstance(payload, dict):
        payload = _public(payload)
    return JSONResponse(payload, status_code=resp.status_code)


@router.get("/streams")
async def list_streams():
    """Coach index of jobs — used by the app to mark On coach / Ready rows."""
    async with httpx.AsyncClient(timeout=15) as client:
        resp = await client.get(f"{STREAMD}/streams")
    return _upstream_json(resp)


@router.post("/streams")
async def open_stream(request: Request):
    body = await request.body()
    async with httpx.AsyncClient(timeout=30) as client:
        resp = await client.post(
            f"{STREAMD}/streams",
            content=body,
            headers={"Content-Type": request.headers.get("content-type", "application/json")},
        )
    return _upstream_json(resp)


@router.get("/streams/{info_hash}")
async def stream_status(info_hash: str):
    info_hash = _hash(info_hash)
    async with httpx.AsyncClient(timeout=15) as client:
        resp = await client.get(f"{STREAMD}/streams/{info_hash}")
    return _upstream_json(resp)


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
