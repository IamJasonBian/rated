"""
Rated - HTTP API wrapper

Wraps the service classes from rated_backend.py with FastAPI routes so
the frontend (Vite dev / Netlify build) can talk to them via fetch().

Run locally:
    make install && make dev
or:
    uvicorn api:app --reload

Then open http://localhost:8000/docs to test every endpoint.

Storage: SQLAlchemy → SQLite (backend/rated.db) by default. Set DATABASE_URL
to a Postgres URL (e.g. Netlify DB / Neon) and it works the same way.
The DB file persists across server restarts; delete it (or run `make db-reset`)
to wipe back to seeded fixtures.
"""

import os
import secrets
import time
import uuid
from contextlib import asynccontextmanager
from typing import Any, Optional

import structlog
from fastapi import Body, Depends, FastAPI, Header, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel
from slowapi import Limiter, _rate_limit_exceeded_handler
from slowapi.errors import RateLimitExceeded
from slowapi.util import get_remote_address
from sqlalchemy import delete, select, func, or_, text
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session

import httpx

import presign
from db import get_db, init_db, SessionLocal
from logging_config import configure_logging, get_logger, init_sentry
from models import FollowRow, MovieRow, RankingRow, ReviewRow, StreamPlaybackRow, UserRow
from rated_backend import App, Movie
import recommend
import tickets
import tmdb

# Configure logging + Sentry as early as possible — before FastAPI imports
# anything else that might log.
configure_logging()
init_sentry()
log = get_logger("api")


# OpenAPI tag descriptions show up as section headers in /docs and /redoc.
TAGS = [
    {"name": "Health",    "description": "Liveness + readiness checks for hosts."},
    {"name": "Movies",    "description": "Catalog, search, leaderboard, per-movie aggregates."},
    {"name": "Users",     "description": "Profiles, follow graph, user search."},
    {"name": "Auth",      "description": "Login (Google OAuth stub) + username claim."},
    {"name": "Rankings",  "description": "1–10 scores. One per (user, movie). Upsert semantics."},
    {"name": "Watchlist", "description": "Plan-to-watch list."},
    {"name": "Saved",     "description": "Bookmarks."},
    {"name": "Playbacks", "description": "Streams each user started."},
    {"name": "Reviews",   "description": "Written reviews. One per (user, movie)."},
    {"name": "Feed",      "description": "Activity from followed users."},
    {"name": "TMDB",      "description": "Cached proxy to The Movie Database. Frontend should call these instead of api.themoviedb.org so the API key stays server-side."},
    {"name": "Notifications", "description": "In-app notifications. Auto-created on follow today."},
    {"name": "Records",   "description": "Flexible, Airtable-shaped data store. Token-gated (Authorization: Bearer <AGENT_API_TOKEN>) so Claude instances and Airtable-compatible data-entry tools can read/write arbitrary tables of JSON records without code changes."},
]


# ─── App init ─────────────────────────────────────────────────────────────────

@asynccontextmanager
async def lifespan(_app: FastAPI):
    """Startup-then-shutdown hook. Init schema + seed fixtures on boot;
    nothing to do on shutdown beyond what the worker already cleans up.
    Replaces the deprecated @app.on_event("startup") pattern."""
    init_db()
    db = SessionLocal()
    try:
        if db.execute(select(func.count()).select_from(MovieRow)).scalar() == 0:
            _seed_initial(db)
            print("[seed] inserted fixture movies + 8 mock users + rankings")
        else:
            print("[startup] DB has data — skipping seed")
            app_instance.seed_movies(db, _seed_movies())  # backfills null posters
    finally:
        db.close()
    yield


app = FastAPI(title="Rated API", version="0.1.0", openapi_tags=TAGS, lifespan=lifespan)
import stream_proxy
app.include_router(stream_proxy.router)

# CORS — read allowlist from env. ALLOWED_ORIGINS in prod is a comma-separated
# list of frontend URLs (e.g. "https://silver-salamander-08daf4.netlify.app").
# Local dev origins are always appended so a production deploy can be tested
# against from a developer's machine without touching env vars.
_DEV_ORIGINS = ["http://localhost:5173", "http://127.0.0.1:5173"]
_origins_env = os.environ.get("ALLOWED_ORIGINS", "").strip()
if _origins_env:
    _explicit = [o.strip() for o in _origins_env.split(",") if o.strip()]
    ALLOWED_ORIGINS = _explicit + [o for o in _DEV_ORIGINS if o not in _explicit]
else:
    ALLOWED_ORIGINS = list(_DEV_ORIGINS)

app.add_middleware(
    CORSMiddleware,
    allow_origins=ALLOWED_ORIGINS,
    allow_methods=["*"],
    allow_headers=["*"],
)


# ─── Rate limiting ───────────────────────────────────────────────────────────
# slowapi is in-process — fine for a single uvicorn worker. For multi-worker
# Postgres-backed deploys, swap the storage backend to redis://. The keys are
# the client IP (or X-Forwarded-For when behind a proxy).
# RATE_LIMITS=0 disables them — only for local load sims (build/loadsim).
limiter = Limiter(key_func=get_remote_address, default_limits=["120/minute"],
                  enabled=os.environ.get("RATE_LIMITS", "1") != "0")
app.state.limiter = limiter
app.add_exception_handler(RateLimitExceeded, _rate_limit_exceeded_handler)


# ─── Request logging + per-request request_id ────────────────────────────────
# Every request gets a uuid bound into structlog's contextvars so all log lines
# emitted during the request carry it. Returned as X-Request-Id so clients can
# include it in bug reports.
@app.middleware("http")
async def _request_context(request: Request, call_next):
    rid = request.headers.get("x-request-id") or str(uuid.uuid4())
    structlog.contextvars.clear_contextvars()
    structlog.contextvars.bind_contextvars(
        request_id=rid,
        method=request.method,
        path=request.url.path,
    )
    start = time.perf_counter()
    try:
        response = await call_next(request)
    except Exception:
        log.exception("request.unhandled_exception")
        raise
    duration_ms = round((time.perf_counter() - start) * 1000, 1)
    log.info(
        "request.completed",
        status=response.status_code,
        duration_ms=duration_ms,
    )
    response.headers["x-request-id"] = rid
    return response


# Service singletons. Stateless — each method takes a Session.
app_instance = App()


# ─── Pagination helper ────────────────────────────────────────────────────────
# Clamp user-supplied paging params so a malicious or buggy client can't ask
# for ?limit=10000000 and OOM the server. Defaults match what the routes had
# before pagination was added.

PAGE_LIMIT_DEFAULT = 50
PAGE_LIMIT_MAX = 200


def _clamp_pagination(limit: Optional[int], offset: Optional[int],
                      default: int = PAGE_LIMIT_DEFAULT) -> tuple[int, int]:
    lim = max(1, min(int(limit or default), PAGE_LIMIT_MAX))
    off = max(0, int(offset or 0))
    return lim, off


# ─── Auth helpers ─────────────────────────────────────────────────────────────
# Accept session_token from EITHER:
#   Authorization: Bearer <token>     (preferred — doesn't end up in proxy
#                                       access logs the way a query param does)
#   ?session_token=<token>            (legacy — kept so older frontends and
#                                       quick curl one-liners keep working)
# Header wins if both are present.

def _extract_token(authorization: Optional[str], session_token: str) -> str:
    """Pull the bearer token out of either source. Returns "" if neither set."""
    if authorization:
        # Tolerate "Bearer <tok>" and bare "<tok>" — anything before the last
        # space is the scheme; the rest is the token.
        parts = authorization.strip().split(" ", 1)
        if len(parts) == 2 and parts[0].lower() == "bearer":
            return parts[1].strip()
        return authorization.strip()
    return (session_token or "").strip()


def require_user(
    authorization: Optional[str] = Header(default=None),
    session_token: str = "",
    db: Session = Depends(get_db),
) -> UserRow:
    """FastAPI dependency: resolves the request to a UserRow or raises 401.
    Use this on any endpoint that mutates state."""
    token = _extract_token(authorization, session_token)
    user = app_instance.auth.get_user_from_session(db, token) if token else None
    if not user:
        raise HTTPException(status_code=401, detail="Not logged in")
    return user


def require_self(
    user_id: str,
    authorization: Optional[str] = Header(default=None),
    session_token: str = "",
    db: Session = Depends(get_db),
) -> UserRow:
    """Like require_user, but also verifies the path's user_id matches the
    authenticated user. Pattern for writes scoped to the caller's own data."""
    user = require_user(authorization, session_token, db)
    if user.user_id != user_id:
        raise HTTPException(status_code=403, detail="Not allowed")
    return user


# ─── Agent / service-token auth ───────────────────────────────────────────────
# Distinct from the per-user session tokens above: AGENT_API_TOKEN is a static
# secret (or comma-separated list of secrets) that grants machine clients —
# Claude instances, an Airtable-compatible data-entry tool, n8n, etc. — access
# to the flexible Records API. Modeled on reflight's bearer-token gateway:
# present `Authorization: Bearer <token>` and the request is let through; this
# is exactly the header Airtable's own clients send their PAT in, so a
# pyairtable/airtable.js client pointed at this host with this token Just Works.

def _agent_tokens() -> set[str]:
    raw = os.environ.get("AGENT_API_TOKEN", "").strip()
    return {t.strip() for t in raw.split(",") if t.strip()}


def _records_public() -> bool:
    """Staging/sandbox toggle. When RECORDS_PUBLIC is truthy the Records API is
    open — no token required — so the deploy can be poked at freely while we
    practice. Prod leaves this unset, so AGENT_API_TOKEN is enforced."""
    return os.environ.get("RECORDS_PUBLIC", "").strip().lower() in ("1", "true", "yes", "on")


def require_agent(
    request: Request,
    authorization: Optional[str] = Header(default=None),
    session_token: str = "",
    scope: str = "",
    exp: int = 0,
    sig: str = "",
) -> bool:
    """FastAPI dependency gating the Records API. Three ways in:

    - RECORDS_PUBLIC truthy → open (public staging). Always allowed.
    - A valid static token via `Authorization: Bearer` or `?session_token=`
      (constant-time compared against AGENT_API_TOKEN).
    - A valid HMAC pre-signed URL — `?scope=&exp=&sig=` — which carries a
      signature instead of the raw secret, so the URL can be shared/logged
      without leaking the key and is scoped to a path prefix. See presign.py.

    Failure modes: 503 when nothing is configured (fail closed, not open),
    401 when the presented credential is missing or wrong.
    """
    if _records_public():
        return True
    tokens = _agent_tokens()
    presented = _extract_token(authorization, session_token)
    if presented and any(secrets.compare_digest(presented, t) for t in tokens):
        return True
    if sig and presign.verify(request.url.path, scope, exp, sig):
        return True
    if not tokens and not presign.signing_key():
        raise HTTPException(
            status_code=503,
            detail="Records API is disabled — set AGENT_API_TOKEN (or RECORDS_PUBLIC for a sandbox).",
        )
    raise HTTPException(status_code=401, detail="Invalid or missing API token")


# ─── Initial seed ─────────────────────────────────────────────────────────────
# Schema init + seed runs from the lifespan handler above on app startup.

_TMDB_POSTER = "https://image.tmdb.org/t/p/w500"


def _seed_movies() -> list[MovieRow]:
    return [
        Movie("m-001", "Interstellar",    "Sci-Fi",   f"{_TMDB_POSTER}/yQvGrMoipbRoddT0ZR8tPoR7NfX.jpg", 2014),
        Movie("m-002", "Parasite",        "Thriller", f"{_TMDB_POSTER}/7IiTTgloJzvGI1TAYymCfbfl3vT.jpg", 2019),
        Movie("m-003", "The Dark Knight", "Action",   f"{_TMDB_POSTER}/qJ2tW6WMUDux911r6m7haRef0WH.jpg", 2008),
        Movie("m-004", "Whiplash",        "Drama",    f"{_TMDB_POSTER}/7fn624j5lj3xTme2SgiLCeuedmO.jpg", 2014),
        Movie("m-005", "RRR",             "Action",   f"{_TMDB_POSTER}/wE0I6efAW4cDDmZQWtwZMOW44EJ.jpg", 2022),
    ]


def _seed_initial(db: Session) -> None:
    app_instance.seed_movies(db, _seed_movies())

    def _user(username, name, email):
        user = app_instance.auth.google_login(db, f"sub_seed_{username}|{name}|{email}")
        app_instance.auth.claim_username(db, user, username)
        return user

    seeds = [
        ("cinephile99", "Cinephile",  "cinephile@example.com",
            [("m-002", 10), ("m-001", 9), ("m-004", 9), ("m-003", 8)]),
        ("filmfreak",   "Film Freak", "filmfreak@example.com",
            [("m-003", 10), ("m-001", 9), ("m-002", 8)]),
        ("reeltalks",   "Reel Talks", "reeltalks@example.com",
            [("m-002", 10), ("m-005", 9), ("m-004", 8), ("m-003", 7)]),
        ("maya",        "Maya",       "maya@example.com",
            [("m-004", 10), ("m-001", 9), ("m-002", 9)]),
        ("jasonk",      "Jason K",    "jasonk@example.com",
            [("m-001", 10), ("m-003", 9)]),
        ("josh",        "Josh",       "josh@example.com",
            [("m-005", 10), ("m-002", 8)]),
        ("lina",        "Lina",       "lina@example.com",
            [("m-004", 10), ("m-002", 9), ("m-001", 8)]),
        ("carlos",      "Carlos",     "carlos@example.com",
            [("m-005", 10), ("m-003", 9), ("m-001", 7)]),
    ]
    for username, name, email, ranks in seeds:
        user = _user(username, name, email)
        for movie_id, score in ranks:
            app_instance.ranking_service.add_ranking(db, user.user_id, movie_id, score)


# ─── Pydantic request bodies ──────────────────────────────────────────────────

class LoginRequest(BaseModel):
    id_token: str  # stub format: "sub|name|email"

# Optional metadata sent alongside any movie-mutating request. The backend
# auto-creates the movie row when a TMDB-sourced film is referenced for the
# first time — see ensure_movie_exists in rated_backend. Title is the only
# required field for that path; the rest are best-effort for nicer display.
class MovieMeta(BaseModel):
    title: Optional[str] = None
    genre: Optional[str] = None
    poster_url: Optional[str] = None
    year: Optional[int] = None

class RankRequest(BaseModel):
    movie_id: str
    score: int
    movie_meta: Optional[MovieMeta] = None

class PairwiseRequest(BaseModel):
    winner_movie_id: str
    loser_movie_id: str

class WatchlistAddRequest(BaseModel):
    movie_id: str
    item_type: Optional[str] = "catalog"

class FollowRequest(BaseModel):
    followee_id: str

class UsernameClaimRequest(BaseModel):
    username: str

class SavedAddRequest(BaseModel):
    movie_id: str
    movie_meta: Optional[MovieMeta] = None

class PlaybackPutRequest(BaseModel):
    movie_id: str
    movie_title: str
    poster_url: Optional[str] = None
    imdb_id: Optional[str] = None
    release_name: str
    quality: str
    bucket: str
    size: Optional[str] = None
    file_idx: Optional[int] = None
    started_at: Optional[float] = None

class ReviewSubmitRequest(BaseModel):
    movie_id: str
    rating: int
    text: str
    movie_meta: Optional[MovieMeta] = None

class PrivacyUpdateRequest(BaseModel):
    is_private: bool

class ReportRequest(BaseModel):
    target_type:  str
    target_id:    str
    target_label: Optional[str] = None
    reason_key:   str
    reason_label: Optional[str] = None

class FeedReplyRequest(BaseModel):
    body: str


# ─── Health ──────────────────────────────────────────────────────────────────

@app.get("/", tags=["Health"])
def root(db: Session = Depends(get_db)):
    movies = db.execute(select(func.count()).select_from(MovieRow)).scalar() or 0
    users = db.execute(select(func.count()).select_from(UserRow)).scalar() or 0
    return {
        "service": "rated-api",
        "status": "ok",
        "movies_seeded": movies,
        "users_registered": users,
    }


def _healthz_impl(db: Session):
    """Liveness + DB-readiness check. 200 when reachable + DB responding,
    503 when the DB connection is broken. Hosts (Render, Fly, k8s) hit this
    every few seconds — keep it cheap."""
    try:
        db.execute(text("SELECT 1"))
        return {"status": "ok", "db": "ok"}
    except SQLAlchemyError as e:
        raise HTTPException(status_code=503, detail={"status": "fail", "db": str(e)[:200]})


@app.get("/healthz", tags=["Health"])
def healthz(db: Session = Depends(get_db)):
    return _healthz_impl(db)


# Alias: Replit's edge proxy reserves /healthz for its own liveness probes,
# so external traffic to /healthz never reaches our app. /health is the
# externally-callable equivalent — same response shape.
@app.get("/health", tags=["Health"])
def health(db: Session = Depends(get_db)):
    return _healthz_impl(db)


# ─── Movies ──────────────────────────────────────────────────────────────────
# /movies/top must come before /movies/{movie_id} so "top" isn't matched as id.

@app.get("/movies", tags=["Movies"])
def list_movies(
    q: Optional[str] = None,
    genre: Optional[str] = None,
    ids: Optional[str] = None,
    limit: int = 100,
    offset: int = 0,
    db: Session = Depends(get_db),
):
    """List movies. Optional ?q=<title-substring> and ?genre=<exact-match>.
    ?ids=m-001,m-002 fetches up to 100 movies by id (order preserved).
    Paginate with ?limit=&offset= (limit clamped to 200 max)."""
    if ids is not None:
        id_list = [i.strip() for i in ids.split(",") if i.strip()][:100]
        if not id_list:
            return []
        found = {
            m.movie_id: m
            for m in db.execute(
                select(MovieRow).where(MovieRow.movie_id.in_(id_list))
            ).scalars()
        }
        return [found[i].to_dict() for i in id_list if i in found]
    lim, off = _clamp_pagination(limit, offset, default=100)
    stmt = select(MovieRow)
    if q:
        stmt = stmt.where(func.lower(MovieRow.title).like(f"%{q.lower()}%"))
    if genre:
        stmt = stmt.where(func.lower(MovieRow.genre) == genre.lower())
    stmt = stmt.order_by(MovieRow.title).offset(off).limit(lim)
    return [m.to_dict() for m in db.execute(stmt).scalars()]


@app.get("/movies/top", tags=["Movies"])
def top_movies(n: int = 10, db: Session = Depends(get_db)):
    return [
        {"movie": m.to_dict(), "avg_score": s}
        for m, s in app_instance.ranking_service.top_movies(db, n)
    ]


@app.get("/movies/{movie_id}", tags=["Movies"])
def get_movie(movie_id: str, db: Session = Depends(get_db)):
    movie = db.get(MovieRow, movie_id)
    if not movie:
        raise HTTPException(status_code=404, detail=f"Movie {movie_id} not found")
    return movie.to_dict()


@app.get("/movies/{movie_id}/reviews", tags=["Reviews"])
def get_movie_reviews(
    movie_id: str,
    limit: int = 50,
    offset: int = 0,
    db: Session = Depends(get_db),
):
    lim, off = _clamp_pagination(limit, offset)
    out = []
    for r in app_instance.review_service.get_for_movie(db, movie_id, limit=lim, offset=off):
        d = r.to_dict()
        author = db.get(UserRow, r.user_id)
        d["username"] = author.username if author else None
        d["display_name"] = author.name if author else None
        out.append(d)
    return out


@app.get("/movies/{movie_id}/stats", tags=["Movies"])
def get_movie_stats(movie_id: str, db: Session = Depends(get_db)):
    """Aggregate counts + average for a single movie. Used by the frontend's
    movie-detail screen — it was already calling this endpoint, just nothing
    was answering."""
    if not db.get(MovieRow, movie_id):
        raise HTTPException(status_code=404, detail=f"Movie {movie_id} not found")
    avg = db.execute(
        select(func.avg(RankingRow.score)).where(RankingRow.movie_id == movie_id)
    ).scalar()
    ranking_count = db.execute(
        select(func.count()).select_from(RankingRow)
        .where(RankingRow.movie_id == movie_id)
    ).scalar() or 0
    review_count = db.execute(
        select(func.count()).select_from(ReviewRow)
        .where(ReviewRow.movie_id == movie_id)
    ).scalar() or 0
    return {
        "movie_id": movie_id,
        "avg_score": round(float(avg), 2) if avg is not None else 0.0,
        "ranking_count": ranking_count,
        "review_count": review_count,
    }


@app.get("/movies/{movie_id}/rankings", tags=["Rankings"])
def list_movie_rankings(
    movie_id: str,
    limit: int = 50,
    offset: int = 0,
    db: Session = Depends(get_db),
):
    """All rankings for a movie, highest score first then most recent."""
    if not db.get(MovieRow, movie_id):
        raise HTTPException(status_code=404, detail=f"Movie {movie_id} not found")
    lim, off = _clamp_pagination(limit, offset)
    rows = db.execute(
        select(RankingRow)
        .where(RankingRow.movie_id == movie_id)
        .order_by(RankingRow.score.desc(), RankingRow.ranked_at.desc())
        .offset(off).limit(lim)
    ).scalars()
    return [r.to_dict() for r in rows]


# ─── Auth ────────────────────────────────────────────────────────────────────

@app.post("/auth/login", tags=["Auth"])
@limiter.limit("10/minute")  # login is cheap to brute-force; cap aggressively
def login(request: Request, req: LoginRequest, db: Session = Depends(get_db)):
    """Exchange an id_token for a session_token.

    When GOOGLE_CLIENT_ID env var is set, id_token must be a real Google JWT
    (signature + audience verified server-side via google-auth).
    Without GOOGLE_CLIENT_ID we fall back to dev-stub format 'sub|name|email'.

    The returned session_token is a 256-bit urlsafe random string stored in
    the sessions table — pass it back as ?session_token=... on protected
    routes (e.g. /auth/username, future write endpoints)."""
    try:
        user = app_instance.auth.google_login(db, req.id_token)
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))
    session = app_instance.auth.create_session(db, user)
    return {
        "user": user.to_dict(),
        "session_token": session.token,
        "expires_at": session.expires_at,
        "user_id": user.user_id,
        "username": user.username,
        "needs_username": user.username is None,
    }


@app.post("/auth/logout", tags=["Auth"])
@limiter.limit("30/minute")
def logout(request: Request, session_token: str = "", db: Session = Depends(get_db)):
    """Invalidate the given session token. Idempotent — returns ok even if
    the token was already gone or never existed."""
    revoked = app_instance.auth.revoke_session(db, session_token) if session_token else False
    return {"ok": True, "revoked": revoked}


@app.get("/auth/username/check/{username}", tags=["Auth"])
def check_username(username: str, db: Session = Depends(get_db)):
    err = app_instance.auth.validate_username(username)
    if err:
        return {"available": False, "reason": err}
    if app_instance.auth.is_username_taken(db, username):
        return {"available": False, "reason": "Username already taken"}
    return {"available": True}


@app.post("/auth/username", tags=["Auth"])
@limiter.limit("20/minute")  # username squat-prevention
def claim_username(
    request: Request,
    body: UsernameClaimRequest,
    user: UserRow = Depends(require_user),
    db: Session = Depends(get_db),
):
    """Claim a username for the user identified by session_token.
    Returns 401 if the token is missing, unknown, or expired."""
    err = app_instance.auth.validate_username(body.username)
    if err:
        raise HTTPException(status_code=400, detail=err)
    if user.username != body.username and app_instance.auth.is_username_taken(db, body.username):
        raise HTTPException(status_code=409, detail="Username already taken")
    app_instance.auth.claim_username(db, user, body.username)
    return {"ok": True, "username": body.username, "user_id": user.user_id}


# ─── Users ───────────────────────────────────────────────────────────────────

@app.get("/users", tags=["Users"])
def list_users(
    q: Optional[str] = None,
    limit: int = 50,
    offset: int = 0,
    db: Session = Depends(get_db),
):
    """List users for discovery. Optional ?q=<substring> matches both
    username (case-insensitive) and display name. Paginate with ?limit=&offset=."""
    lim, off = _clamp_pagination(limit, offset)
    stmt = select(UserRow)
    if q:
        like = f"%{q.lower()}%"
        stmt = stmt.where(or_(
            func.lower(UserRow.username).like(like),
            func.lower(UserRow.name).like(like),
        ))
    stmt = stmt.order_by(UserRow.created_at).offset(off).limit(lim)
    return [u.to_dict() for u in db.execute(stmt).scalars()]


def _list_follow_edge(db: Session, user_id: str, *, side: str,
                      limit: int = 50, offset: int = 0) -> list[dict]:
    """Shared helper for /followers and /following.
    side='followers' → users following user_id.
    side='following' → users user_id is following."""
    if not db.get(UserRow, user_id):
        raise HTTPException(status_code=404, detail=f"User {user_id} not found")
    lim, off = _clamp_pagination(limit, offset)
    if side == "followers":
        join_col, where_col = FollowRow.follower_id, FollowRow.followee_id
    else:
        join_col, where_col = FollowRow.followee_id, FollowRow.follower_id
    rows = db.execute(
        select(UserRow)
        .join(FollowRow, join_col == UserRow.user_id)
        .where(where_col == user_id, FollowRow.state == "approved")
        .order_by(FollowRow.created_at.desc())
        .offset(off).limit(lim)
    ).scalars()
    return [u.to_dict() for u in rows]


@app.get("/users/{user_id}/followers", tags=["Users"])
def list_followers(user_id: str, limit: int = 50, offset: int = 0,
                   db: Session = Depends(get_db)):
    return _list_follow_edge(db, user_id, side="followers", limit=limit, offset=offset)


@app.get("/users/{user_id}/following", tags=["Users"])
def list_following(user_id: str, limit: int = 50, offset: int = 0,
                   db: Session = Depends(get_db)):
    return _list_follow_edge(db, user_id, side="following", limit=limit, offset=offset)


@app.get("/users/{user_id}", tags=["Users"])
def get_user(user_id: str, db: Session = Depends(get_db)):
    user = db.get(UserRow, user_id)
    if not user:
        raise HTTPException(status_code=404, detail=f"User {user_id} not found")
    d = user.to_dict()
    d["follower_count"] = app_instance.feed_service.follower_count(db, user_id)
    d["following_count"] = app_instance.feed_service.following_count(db, user_id)
    return d


class UserUpdateRequest(BaseModel):
    name: Optional[str] = None
    avatar_url: Optional[str] = None
    is_private: Optional[bool] = None


@app.patch("/users/{user_id}", tags=["Users"])
def update_user(
    user_id: str,
    body: UserUpdateRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    """Patch profile fields. Only the user themselves can edit their row."""
    try:
        user = app_instance.auth.update_profile(
            db, user_id,
            name=body.name,
            avatar_url=body.avatar_url,
            is_private=body.is_private,
        )
        return user.to_dict()
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.delete("/users/{user_id}", tags=["Users"])
def delete_account(
    user_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    """Permanently delete the user and every row that references them.
    Auth-gated to require_self — only the user themselves (with a valid
    Bearer session) can delete their own account."""
    try:
        app_instance.delete_account(db, user_id)
        return {"ok": True}
    except ValueError as e:
        raise HTTPException(status_code=404, detail=str(e))


@app.get("/users/by-username/{username}", tags=["Users"])
def get_user_by_username(username: str, db: Session = Depends(get_db)):
    user = app_instance.auth.find_by_username(db, username)
    if not user:
        raise HTTPException(status_code=404, detail=f"@{username} not found")
    d = user.to_dict()
    d["follower_count"] = app_instance.feed_service.follower_count(db, user.user_id)
    d["following_count"] = app_instance.feed_service.following_count(db, user.user_id)
    return d


@app.get("/users/{user_id}/stats", tags=["Users"])
def get_user_stats(user_id: str, db: Session = Depends(get_db)):
    """Aggregate counts + tastes for a user's profile screen.
    All numbers are computed server-side so the UI doesn't reimplement them."""
    user = db.get(UserRow, user_id)
    if not user:
        raise HTTPException(status_code=404, detail=f"User {user_id} not found")

    rank_count = db.execute(
        select(func.count()).select_from(RankingRow).where(RankingRow.user_id == user_id)
    ).scalar() or 0

    avg_score = db.execute(
        select(func.avg(RankingRow.score)).where(RankingRow.user_id == user_id)
    ).scalar()

    review_count = db.execute(
        select(func.count()).select_from(ReviewRow).where(ReviewRow.user_id == user_id)
    ).scalar() or 0

    # Top genres: GROUP BY genre on the user's rankings, sort by count desc.
    top_genres = [
        {"genre": g, "count": int(c)}
        for g, c in db.execute(
            select(MovieRow.genre, func.count(RankingRow.id))
            .join(RankingRow, RankingRow.movie_id == MovieRow.movie_id)
            .where(RankingRow.user_id == user_id, MovieRow.genre.isnot(None))
            .group_by(MovieRow.genre)
            .order_by(func.count(RankingRow.id).desc())
            .limit(5)
        )
    ]

    # Most recent rankings — full movie + score, capped at 10.
    recent = list(db.execute(
        select(RankingRow)
        .where(RankingRow.user_id == user_id)
        .order_by(RankingRow.ranked_at.desc())
        .limit(10)
    ).scalars())

    return {
        "user_id": user_id,
        "ranking_count": rank_count,
        "review_count": review_count,
        "avg_score": round(float(avg_score), 2) if avg_score is not None else 0.0,
        "follower_count": app_instance.feed_service.follower_count(db, user_id),
        "following_count": app_instance.feed_service.following_count(db, user_id),
        "top_genres": top_genres,
        "recent_rankings": [r.to_dict() for r in recent],
    }


# ─── Rankings ────────────────────────────────────────────────────────────────

@app.post("/users/{user_id}/rankings", tags=["Rankings"])
def add_ranking(
    user_id: str,
    body: RankRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    try:
        ranking = app_instance.ranking_service.add_ranking(
            db, user_id, body.movie_id, body.score,
            movie_meta=body.movie_meta.dict() if body.movie_meta else None,
        )
        _ratings_cache["at"] = 0.0
        return ranking.to_dict()
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.get("/users/{user_id}/rankings", tags=["Rankings"])
def get_user_rankings(user_id: str, limit: int = 50, offset: int = 0,
                      db: Session = Depends(get_db)):
    lim, off = _clamp_pagination(limit, offset)
    return [r.to_dict() for r in app_instance.ranking_service.user_rankings(
        db, user_id, limit=lim, offset=off,
    )]


@app.get("/users/{user_id}/movies/{movie_id}/tickets", tags=["Tickets"])
def get_ticket_cta(user_id: str, movie_id: str, db: Session = Depends(get_db)):
    """"Buy tickets" CTA for a movie, shown once the viewer and at least one
    person they follow have both rated it. `co_raters` are those followees,
    highest score first; `url` is the (affiliate-wrapped when configured)
    Fandango link. The frontend renders the button only when `show` is true."""
    movie = db.get(MovieRow, movie_id)
    if not movie:
        raise HTTPException(status_code=404, detail=f"Movie {movie_id} not found")
    viewer_rated = db.execute(
        select(RankingRow.id).where(
            RankingRow.user_id == user_id, RankingRow.movie_id == movie_id,
        )
    ).first() is not None
    followees = (
        select(FollowRow.followee_id)
        .where(FollowRow.follower_id == user_id, FollowRow.state == "approved")
    )
    rows = db.execute(
        select(RankingRow)
        .where(RankingRow.movie_id == movie_id, RankingRow.user_id.in_(followees))
        .order_by(RankingRow.score.desc(), RankingRow.ranked_at.desc())
        .limit(10)
    ).scalars()
    co_raters = [
        {
            "user_id":    r.user.user_id,
            "username":   r.user.username,
            "name":       r.user.name,
            "avatar_url": r.user.avatar_url,
            "score":      r.score,
        }
        for r in rows
    ]
    return {
        "movie_id":     movie_id,
        "title":        movie.title,
        "show":         viewer_rated and bool(co_raters),
        "viewer_rated": viewer_rated,
        "co_raters":    co_raters,
        "label":        "Buy tickets",
        **tickets.ticket_link(movie.title),
    }


_RATINGS_TTL = 60.0
_ratings_cache: dict[str, Any] = {"at": 0.0, "by_user": {}}


def _all_ratings(db: Session) -> dict[str, dict[str, int]]:
    """Every rating grouped by user, reloaded at most once per _RATINGS_TTL.
    Others' new ratings show up within a minute; the viewer's own are read
    fresh per request."""
    now = time.monotonic()
    if now - _ratings_cache["at"] > _RATINGS_TTL:
        _ratings_cache["by_user"] = recommend.group_by_user(db.execute(
            select(RankingRow.user_id, RankingRow.movie_id, RankingRow.score)
        ).all())
        _ratings_cache["at"] = now
    return _ratings_cache["by_user"]


@app.get("/users/{user_id}/recommendations", tags=["Movies"])
def get_recommendations(user_id: str, n: int = 10, db: Session = Depends(get_db)):
    """"For you" picks: unrated movies scored by raters with similar taste
    (followees boosted). Cold start (no ratings yet) falls back to the
    leaderboard with `reason: "popular"`."""
    if not db.get(UserRow, user_id):
        raise HTTPException(status_code=404, detail=f"User {user_id} not found")
    n = max(1, min(n, 50))
    following = set(db.execute(
        select(FollowRow.followee_id)
        .where(FollowRow.follower_id == user_id, FollowRow.state == "approved")
    ).scalars())
    by_user = dict(_all_ratings(db))
    by_user[user_id] = dict(db.execute(
        select(RankingRow.movie_id, RankingRow.score).where(RankingRow.user_id == user_id)
    ).all())
    recs = recommend.recommend(user_id, by_user, following, n)
    if not recs:
        return [
            {"movie": m.to_dict(), "predicted": round(float(s), 2),
             "support": 0.0, "because": [], "reason": "popular"}
            for m, s in app_instance.ranking_service.top_movies(db, n)
        ]
    users = {
        u.user_id: u.username or u.name
        for u in db.execute(select(UserRow).where(
            UserRow.user_id.in_({b for r in recs for b in r["because"]})
        )).scalars()
    }
    movies = {
        m.movie_id: m for m in db.execute(select(MovieRow).where(
            MovieRow.movie_id.in_([r["movie_id"] for r in recs])
        )).scalars()
    }
    return [
        {
            "movie":     movies[r["movie_id"]].to_dict(),
            "predicted": r["predicted"],
            "support":   r["support"],
            "because":   [users.get(b, b) for b in r["because"]],
            "reason":    "similar_taste",
        }
        for r in recs if r["movie_id"] in movies
    ]


@app.post("/users/{user_id}/pairwise", tags=["Rankings"])
def record_pairwise(
    user_id: str,
    body: PairwiseRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    row = app_instance.ranking_service.record_pairwise(
        db, user_id, body.winner_movie_id, body.loser_movie_id,
    )
    return {
        "user_id": row.user_id,
        "winner_movie_id": row.winner_movie_id,
        "loser_movie_id": row.loser_movie_id,
        "timestamp": row.timestamp,
    }


# ─── Feed ────────────────────────────────────────────────────────────────────

@app.post("/users/{user_id}/follow", tags=["Feed"])
def follow(
    user_id: str,
    body: FollowRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    """Follow another user. If the followee is private, the response state is
    "pending" and they must approve via /follow-requests; otherwise "approved"
    and the follow takes effect immediately."""
    try:
        result = app_instance.feed_service.follow(db, user_id, body.followee_id)
        return {"ok": True, "state": result["state"]}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.delete("/users/{user_id}/follow/{followee_id}", tags=["Feed"])
def unfollow(
    user_id: str,
    followee_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    """Remove a follow edge. Works on approved follows (unfollow) and pending
    ones (cancel-the-request from the requester side)."""
    app_instance.feed_service.unfollow(db, user_id, followee_id)
    return {"ok": True}


# ─── Privacy + follow-request approvals ──────────────────────────────────────
# All four routes use the single canonical require_self FastAPI dep (defined
# above near the auth helpers) — auth via Bearer header preferred, query-param
# session_token still accepted for back-compat.

@app.post("/users/{user_id}/privacy", tags=["Users"])
def set_privacy(
    user_id: str,
    body: PrivacyUpdateRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    """Toggle the user's account privacy. Requires the user's own session.
    Existing followers are kept regardless — only future follow attempts on a
    private account route to "pending"."""
    try:
        user = app_instance.feed_service.set_privacy(db, user_id, body.is_private)
    except ValueError as e:
        raise HTTPException(status_code=404, detail=str(e))
    return {"ok": True, "is_private": user.is_private}


@app.get("/users/{user_id}/follow-requests", tags=["Users"])
def list_follow_requests(
    user_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    """Pending follow requests on the current user's private account.
    Self-only — only the user can see who's asking to follow them."""
    return [u.to_dict() for u in app_instance.feed_service.list_pending_requests(db, user_id)]


@app.post("/users/{user_id}/follow-requests/{follower_id}/approve", tags=["Users"])
def approve_follow_request(
    user_id: str,
    follower_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    if not app_instance.feed_service.approve_request(db, user_id, follower_id):
        raise HTTPException(status_code=404, detail="No pending follow request from that user")
    return {"ok": True, "state": "approved"}


@app.delete("/users/{user_id}/follow-requests/{follower_id}", tags=["Users"])
def reject_follow_request(
    user_id: str,
    follower_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    """Reject a pending follow request — same effect as the requester
    canceling, except initiated by the followee."""
    if not app_instance.feed_service.reject_request(db, user_id, follower_id):
        raise HTTPException(status_code=404, detail="No pending follow request from that user")
    return {"ok": True}


@app.get("/users/{user_id}/feed", tags=["Feed"])
def get_feed(user_id: str, limit: int = 20, offset: int = 0,
             db: Session = Depends(get_db)):
    lim, off = _clamp_pagination(limit, offset, default=20)
    try:
        return [r.to_dict() for r in app_instance.feed_service.get_feed(
            db, user_id, limit=lim, offset=off,
        )]
    except ValueError as e:
        raise HTTPException(status_code=404, detail=str(e))


# ─── Watchlist ───────────────────────────────────────────────────────────────

@app.post("/users/{user_id}/watchlist", tags=["Watchlist"])
def add_to_watchlist(
    user_id: str,
    body: WatchlistAddRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    try:
        app_instance.watchlist_service.add(db, user_id, body.movie_id, body.item_type)
        return {"ok": True, "movie_id": body.movie_id}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.delete("/users/{user_id}/watchlist/{movie_id}", tags=["Watchlist"])
def remove_from_watchlist(
    user_id: str,
    movie_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    app_instance.watchlist_service.remove(db, user_id, movie_id)
    return {"ok": True}


@app.get("/users/{user_id}/watchlist", tags=["Watchlist"])
def get_watchlist(user_id: str, limit: int = 50, offset: int = 0,
                  db: Session = Depends(get_db)):
    lim, off = _clamp_pagination(limit, offset)
    return app_instance.watchlist_service.get(db, user_id, limit=lim, offset=off)


# ─── Saved (bookmarks) ───────────────────────────────────────────────────────

@app.post("/users/{user_id}/saved", tags=["Saved"])
def add_saved(
    user_id: str,
    body: SavedAddRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    try:
        app_instance.saved_service.add(
            db, user_id, body.movie_id,
            movie_meta=body.movie_meta.dict() if body.movie_meta else None,
        )
        return {"ok": True, "movie_id": body.movie_id}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.delete("/users/{user_id}/saved/{movie_id}", tags=["Saved"])
def remove_saved(
    user_id: str,
    movie_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    app_instance.saved_service.remove(db, user_id, movie_id)
    return {"ok": True}


@app.get("/users/{user_id}/saved", tags=["Saved"])
def get_saved(user_id: str, limit: int = 50, offset: int = 0,
              db: Session = Depends(get_db)):
    lim, off = _clamp_pagination(limit, offset)
    return app_instance.saved_service.get(db, user_id, limit=lim, offset=off)


# ─── Playbacks (streams a user started) ──────────────────────────────────────

_PLAYBACK_FIELDS = (
    "info_hash", "movie_id", "movie_title", "poster_url", "imdb_id",
    "release_name", "quality", "bucket", "size", "file_idx", "started_at",
)


@app.get("/users/{user_id}/playbacks", tags=["Playbacks"])
def get_playbacks(
    user_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    rows = db.execute(
        select(StreamPlaybackRow)
        .where(StreamPlaybackRow.user_id == user_id)
        .order_by(StreamPlaybackRow.started_at.desc())
    ).scalars()
    return {"playbacks": [{f: getattr(r, f) for f in _PLAYBACK_FIELDS} for r in rows]}


@app.put("/users/{user_id}/playbacks/{info_hash}", tags=["Playbacks"])
def put_playback(
    user_id: str,
    info_hash: str,
    body: PlaybackPutRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    h = stream_proxy._hash(info_hash)
    row = db.execute(
        select(StreamPlaybackRow).where(
            StreamPlaybackRow.user_id == user_id, StreamPlaybackRow.info_hash == h
        )
    ).scalar_one_or_none()
    if row is None:
        row = StreamPlaybackRow(user_id=user_id, info_hash=h)
        db.add(row)
    for f in _PLAYBACK_FIELDS[1:-1]:
        setattr(row, f, getattr(body, f))
    if body.started_at is not None:
        row.started_at = body.started_at
    elif row.started_at is None:
        row.started_at = time.time()
    db.commit()
    return {"ok": True, "info_hash": h}


@app.delete("/users/{user_id}/playbacks/{info_hash}", tags=["Playbacks"])
def delete_playback(
    user_id: str,
    info_hash: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    h = stream_proxy._hash(info_hash)
    db.execute(delete(StreamPlaybackRow).where(
        StreamPlaybackRow.user_id == user_id, StreamPlaybackRow.info_hash == h
    ))
    db.commit()
    return {"ok": True}


@app.delete("/users/{user_id}/playbacks", tags=["Playbacks"])
def clear_playbacks(
    user_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    db.execute(delete(StreamPlaybackRow).where(StreamPlaybackRow.user_id == user_id))
    db.commit()
    return {"ok": True}


# ─── Reviews ─────────────────────────────────────────────────────────────────

@app.post("/users/{user_id}/reviews", tags=["Reviews"])
def submit_review(
    user_id: str,
    body: ReviewSubmitRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    try:
        review = app_instance.review_service.submit(
            db, user_id, body.movie_id, body.rating, body.text,
            movie_meta=body.movie_meta.dict() if body.movie_meta else None,
        )
        return review.to_dict()
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.delete("/users/{user_id}/reviews/{movie_id}", tags=["Reviews"])
def delete_review(
    user_id: str,
    movie_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    if not app_instance.review_service.delete(db, user_id, movie_id):
        raise HTTPException(status_code=404, detail="Review not found")
    return {"ok": True}


@app.get("/users/{user_id}/reviews", tags=["Reviews"])
def get_user_reviews(user_id: str, limit: int = 50, offset: int = 0,
                     db: Session = Depends(get_db)):
    lim, off = _clamp_pagination(limit, offset)
    return [r.to_dict() for r in app_instance.review_service.get_for_user(
        db, user_id, limit=lim, offset=off,
    )]


# ─── TMDB proxy ──────────────────────────────────────────────────────────────
# All routes return TMDB's response body verbatim — pagination, fields, error
# shapes are TMDB's. We add caching + hide the API key. Frontend swaps direct
# `api.themoviedb.org` calls for these.

def _tmdb_unconfigured():
    return HTTPException(
        status_code=503,
        detail="TMDB_API_KEY is not configured on the backend",
    )


async def _proxy_tmdb(path: str, params: Optional[dict] = None,
                     ttl: int = tmdb.TMDB_LIST_TTL):
    if not tmdb.is_configured():
        raise _tmdb_unconfigured()
    try:
        return await tmdb.fetch(path, params=params, ttl=ttl)
    except httpx.HTTPStatusError as e:
        # Pass TMDB's error body through with the original status so the
        # frontend can react (404 → "movie not found", etc.).
        raise HTTPException(
            status_code=e.response.status_code,
            detail=e.response.json() if e.response.headers.get("content-type", "").startswith("application/json") else e.response.text,
        )
    except httpx.HTTPError as e:
        raise HTTPException(status_code=502, detail=f"TMDB upstream error: {e}")


@app.get("/tmdb/popular", tags=["TMDB"])
async def tmdb_popular(page: int = 1):
    return await _proxy_tmdb("/movie/popular", {"page": page})


@app.get("/tmdb/upcoming", tags=["TMDB"])
async def tmdb_upcoming(page: int = 1):
    return await _proxy_tmdb("/movie/upcoming", {"page": page})


@app.get("/tmdb/top-rated", tags=["TMDB"])
async def tmdb_top_rated(page: int = 1):
    return await _proxy_tmdb("/movie/top_rated", {"page": page})


@app.get("/tmdb/search", tags=["TMDB"])
async def tmdb_search(q: str, page: int = 1):
    if not q.strip():
        raise HTTPException(status_code=400, detail="?q= must be non-empty")
    return await _proxy_tmdb("/search/movie", {"query": q, "page": page})


@app.get("/tmdb/movie/{tmdb_id}", tags=["TMDB"])
async def tmdb_movie(tmdb_id: int):
    return await _proxy_tmdb(f"/movie/{tmdb_id}", {"append_to_response": "videos,credits"},
                             ttl=tmdb.TMDB_DETAIL_TTL)


@app.get("/tmdb/cache-stats", tags=["TMDB"])
def tmdb_cache_stats():
    """Tiny observability hook — how many distinct paths are cached + whether
    the API key is configured at all. Useful when the frontend's TMDB calls
    are silently falling back to mock data."""
    return {
        "cache_entries": tmdb.cache_size(),
        "configured":    tmdb.is_configured(),
    }


# ─── Notifications ───────────────────────────────────────────────────────────

@app.get("/users/{user_id}/notifications", tags=["Notifications"])
def list_notifications(
    user_id: str,
    unread_only: bool = False,
    type: Optional[str] = None,   # noqa: A002 — query-param shadow is fine here
    limit: int = 50,
    offset: int = 0,
    db: Session = Depends(get_db),
):
    """Notifications for {user_id}, newest first. ?unread_only=true filters
    to unread; ?type=follow|review|rank filters to one kind. Always includes
    the unread_count so the badge and the list share one round-trip.
    Each item carries an `actor` object (username/name) JOINed at read time
    so renaming the actor doesn't leave stale text behind."""
    if not db.get(UserRow, user_id):
        raise HTTPException(status_code=404, detail=f"User {user_id} not found")
    lim, off = _clamp_pagination(limit, offset)
    try:
        items = app_instance.notification_service.list_for_user(
            db, user_id,
            unread_only=unread_only,
            type_filter=type,
            limit=lim, offset=off,
        )
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))
    return {
        "items": items,
        "unread_count": app_instance.notification_service.unread_count(db, user_id),
    }


@app.post("/users/{user_id}/notifications/{notification_id}/read", tags=["Notifications"])
def mark_notification_read(
    user_id: str,
    notification_id: int,
    db: Session = Depends(get_db),
):
    ok = app_instance.notification_service.mark_one_read(db, user_id, notification_id)
    if not ok:
        raise HTTPException(status_code=404, detail="Notification not found")
    return {"ok": True}


@app.post("/users/{user_id}/notifications/mark-all-read", tags=["Notifications"])
def mark_all_notifications_read(user_id: str, db: Session = Depends(get_db)):
    if not db.get(UserRow, user_id):
        raise HTTPException(status_code=404, detail=f"User {user_id} not found")
    n = app_instance.notification_service.mark_all_read(db, user_id)
    return {"ok": True, "marked_read": n}


# ─── Reports ──────────────────────────────────────────────────────────────────

@app.post("/users/{user_id}/reports", tags=["Reports"])
def submit_report(
    user_id: str,
    body: ReportRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    try:
        report = app_instance.report_service.submit(
            db, user_id, body.target_type, body.target_id, body.target_label,
            body.reason_key, body.reason_label,
        )
        return report.to_dict()
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


# ─── Feed likes ──────────────────────────────────────────────────────────────

@app.post("/users/{user_id}/feed-likes/{item_id}", tags=["Feed"])
def toggle_feed_like(
    user_id: str,
    item_id: str,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    try:
        liked = app_instance.feed_like_service.toggle(db, user_id, item_id)
        return {"item_id": item_id, "liked": liked}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.get("/users/{user_id}/feed-likes", tags=["Feed"])
def list_feed_likes(user_id: str, db: Session = Depends(get_db)):
    if not db.get(UserRow, user_id):
        raise HTTPException(status_code=404, detail=f"User {user_id} not found")
    return {"item_ids": app_instance.feed_like_service.list_for_user(db, user_id)}


# ─── Feed replies ────────────────────────────────────────────────────────────

@app.post("/users/{user_id}/feed-replies/{item_id}", tags=["Feed"])
def add_feed_reply(
    user_id: str,
    item_id: str,
    body: FeedReplyRequest,
    _: UserRow = Depends(require_self),
    db: Session = Depends(get_db),
):
    try:
        reply = app_instance.feed_reply_service.add(db, user_id, item_id, body.body)
        return reply.to_dict()
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.get("/feed-items/{item_id}/replies", tags=["Feed"])
def list_feed_replies(item_id: str, limit: int = 50, db: Session = Depends(get_db)):
    """Public — anyone can read replies. Posting still requires auth."""
    return {"replies": app_instance.feed_reply_service.list_for_item(db, item_id, limit=limit)}


# ─── Records (flexible Airtable-compatible store) ─────────────────────────────
# Token-gated CRUD over arbitrary tables of JSON records. Path shape mirrors
# Airtable's REST API: /v0/{baseId}/{tableName}[/{recordId}]. We run a single
# logical base, so {base} is accepted and ignored — point any Airtable client
# (pyairtable, airtable.js, n8n, Zapier) at this host with AGENT_API_TOKEN as
# the PAT and the existing client code works unchanged. A non-coder does data
# entry through such a tool; Claude instances hit the same endpoints to read
# and write. No migration needed to add a table or a field — just write to it.


@app.get("/v0/meta/tables", tags=["Records"])
def list_record_tables(_: bool = Depends(require_agent), db: Session = Depends(get_db)):
    """Discover which tables exist and how many records each holds. Loosely
    analogous to Airtable's metadata API."""
    return {"tables": app_instance.record_service.list_tables(db)}


@app.get("/v0/{base}/{table}", tags=["Records"])
def list_records(
    base: str,
    table: str,
    pageSize: int = 100,        # noqa: N803 — Airtable uses camelCase query params
    offset: int = 0,
    _: bool = Depends(require_agent),
    db: Session = Depends(get_db),
):
    """List records in {table}, newest first. Returns Airtable's envelope:
    {"records": [...]} plus an opaque "offset" cursor when more rows remain."""
    lim, off = _clamp_pagination(pageSize, offset, default=100)
    rows = app_instance.record_service.list_records(db, table, limit=lim, offset=off)
    total = app_instance.record_service.count(db, table)
    out: dict[str, Any] = {"records": [r.to_airtable() for r in rows]}
    if off + len(rows) < total:
        out["offset"] = str(off + len(rows))
    return out


@app.post("/v0/{base}/{table}", tags=["Records"])
def create_records(
    base: str,
    table: str,
    body: dict = Body(...),
    _: bool = Depends(require_agent),
    db: Session = Depends(get_db),
):
    """Create one or more records. Two accepted shapes, both Airtable-native:
      single: {"fields": {...}}              → returns the single record
      batch:  {"records": [{"fields": {...}}]} → returns {"records": [...]}
    """
    try:
        if isinstance(body.get("records"), list):
            fields_list = [(item or {}).get("fields", {}) or {} for item in body["records"]]
            rows = app_instance.record_service.create_records(db, table, fields_list)
            return {"records": [r.to_airtable() for r in rows]}
        if "fields" in body:
            rows = app_instance.record_service.create_records(db, table, [body["fields"] or {}])
            return rows[0].to_airtable()
    except ValueError as e:
        raise HTTPException(status_code=422, detail=str(e))
    raise HTTPException(status_code=422, detail="Body must contain 'fields' or 'records'")


@app.get("/v0/{base}/{table}/{record_id}", tags=["Records"])
def get_record(
    base: str,
    table: str,
    record_id: str,
    _: bool = Depends(require_agent),
    db: Session = Depends(get_db),
):
    row = app_instance.record_service.get_record(db, table, record_id)
    if not row:
        raise HTTPException(status_code=404, detail=f"Record {record_id} not found in {table}")
    return row.to_airtable()


def _update_record_impl(table: str, record_id: str, body: dict, replace: bool, db: Session):
    fields = body.get("fields")
    if fields is None:
        raise HTTPException(status_code=422, detail="Body must contain a 'fields' object")
    try:
        row = app_instance.record_service.update_record(
            db, table, record_id, fields, replace=replace,
        )
    except ValueError as e:
        raise HTTPException(status_code=422, detail=str(e))
    if not row:
        raise HTTPException(status_code=404, detail=f"Record {record_id} not found in {table}")
    return row.to_airtable()


@app.patch("/v0/{base}/{table}/{record_id}", tags=["Records"])
def patch_record(
    base: str,
    table: str,
    record_id: str,
    body: dict = Body(...),
    _: bool = Depends(require_agent),
    db: Session = Depends(get_db),
):
    """Merge the given fields into the record (Airtable PATCH semantics —
    unspecified fields are left untouched)."""
    return _update_record_impl(table, record_id, body, replace=False, db=db)


@app.put("/v0/{base}/{table}/{record_id}", tags=["Records"])
def put_record(
    base: str,
    table: str,
    record_id: str,
    body: dict = Body(...),
    _: bool = Depends(require_agent),
    db: Session = Depends(get_db),
):
    """Replace the record's entire fields object (Airtable PUT semantics —
    fields absent from the body are cleared)."""
    return _update_record_impl(table, record_id, body, replace=True, db=db)


@app.delete("/v0/{base}/{table}/{record_id}", tags=["Records"])
def delete_record(
    base: str,
    table: str,
    record_id: str,
    _: bool = Depends(require_agent),
    db: Session = Depends(get_db),
):
    if not app_instance.record_service.delete_record(db, table, record_id):
        raise HTTPException(status_code=404, detail=f"Record {record_id} not found in {table}")
    return {"deleted": True, "id": record_id}


@app.delete("/users/{user_id}/notifications/{notification_id}", tags=["Notifications"])
def delete_notification(
    user_id: str,
    notification_id: int,
    db: Session = Depends(get_db),
):
    """Permanently remove one notification — for a "clear" gesture in the UI.
    Idempotent on already-deleted ids? No — returns 404, so the client knows
    the row really wasn't there. Mark-read is the soft alternative."""
    ok = app_instance.notification_service.delete(db, user_id, notification_id)
    if not ok:
        raise HTTPException(status_code=404, detail="Notification not found")
    return {"ok": True}
