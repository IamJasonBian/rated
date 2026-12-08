"""
Rated - Movie Ranking Backend (SQLAlchemy edition)

Service classes that wrap the ORM models in models.py. Every method takes a
SQLAlchemy Session as its first argument so FastAPI can inject one per
request via Depends(get_db).

Architecture preserved from the original in-memory version:
    AuthService     auth gateway (Google OAuth stub)
    RankingService  add_ranking, top_movies, pairwise
    FeedService     follow / unfollow / get_feed
    WatchlistService
    SavedMovieService
    ReviewService

The App() class at the bottom wires everything together so callers can do
`app_instance.ranking_service.add_ranking(db, ...)`.
"""

from __future__ import annotations

import enum
import os
import re
import secrets
import time
import uuid
from typing import Optional

from sqlalchemy import delete, select, func
from sqlalchemy.orm import Session

from models import (
    UserRow, MovieRow, RankingRow, PairwiseRow,
    WatchlistRow, SavedRow, ReviewRow, FollowRow, SessionRow,
    NotificationRow, ReportRow, FeedLikeRow, FeedReplyRow, RecordRow,
    StreamPlaybackRow,
)


# Session lifetime — 30 days unless overridden.
SESSION_TTL_SECONDS = int(os.environ.get("SESSION_TTL_SECONDS", 30 * 24 * 3600))


class NotificationType(str, enum.Enum):
    """Closed set of notification kinds. Stored as a string in the DB so
    SQLite/Postgres are both happy without a real ENUM type. Validated in the
    service layer instead. Add new variants here when emitting new kinds."""
    FOLLOW         = "follow"
    FOLLOW_REQUEST = "follow_request"   # private account got asked to be followed
    REVIEW         = "review"           # reserved — not auto-emitted yet
    RANK           = "rank"             # reserved — not auto-emitted yet


# ─── Convenience factories ────────────────────────────────────────────────────

def Movie(movie_id, title, genre=None, poster_url=None, year=None) -> MovieRow:
    """Helper kept for legacy seed code. Returns a MovieRow ready to be added."""
    return MovieRow(
        movie_id=movie_id, title=title, genre=genre,
        poster_url=poster_url, year=year,
    )


# Username validation, unchanged from the original.
_USERNAME_RE = re.compile(r"^[a-z0-9_]{3,20}$")
_RESERVED_USERNAMES = {"admin", "root", "rated", "support", "help", "api", "www"}


# ─── Auth Service ─────────────────────────────────────────────────────────────

class AuthService:
    """
    Google OAuth: when GOOGLE_CLIENT_ID env var is set, treats id_token as a
    real Google JWT and verifies the signature + audience via google-auth.
    Otherwise falls back to the dev-stub format "sub|name|email" so local
    development and tests don't need a Google client set up.
    """

    # Default Google OAuth client ID. Public by design (it ships in the
    # frontend bundle), so embedding it here is safe and means the backend
    # keeps verifying real JWTs even when Replit's env-var store clears
    # itself between deploys. Override via GOOGLE_CLIENT_ID env var if you
    # ever rotate it or fork the project.
    _DEFAULT_GOOGLE_CLIENT_ID = "830176116158-iu98jg23p45sgetoimbjei6mce4ifofu.apps.googleusercontent.com"

    def update_profile(self, db: Session, user_id: str,
                       *, name: Optional[str] = None,
                       avatar_url: Optional[str] = None,
                       is_private: Optional[bool] = None) -> UserRow:
        """Patch profile fields. None = leave unchanged. avatar_url accepts
        either a regular URL or a base64 data URL — storage is the same.
        Capped at ~256KB to keep row sizes reasonable; clients should
        downscale before uploading (CropperModal already produces 256x256
        JPEG, ~30-50KB)."""
        user = db.get(UserRow, user_id)
        if not user:
            raise ValueError(f"User {user_id} not found")
        if avatar_url is not None:
            if len(avatar_url) > 256 * 1024:
                raise ValueError("avatar_url too large — max 256KB")
            user.avatar_url = avatar_url
        if name is not None:
            user.name = name.strip() or user.name
        if is_private is not None:
            user.is_private = bool(is_private)
        db.commit()
        db.refresh(user)
        return user

    def google_login(self, db: Session, id_token: str) -> UserRow:
        client_id = os.environ.get("GOOGLE_CLIENT_ID", "").strip() or self._DEFAULT_GOOGLE_CLIENT_ID
        # Stub format "sub|name|email" is dev-only and currently the only
        # thing the Apple button sends until we ship real Sign-in-with-Apple.
        # Real Google JWTs are dot-segmented and never contain pipes.
        # ALLOW_STUB_AUTH defaults to "1" today so existing flows keep
        # working; flip it to "0" before shipping publicly to lock down
        # impersonation via stub.
        allow_stub = os.environ.get("ALLOW_STUB_AUTH", "1").strip() != "0"
        if "|" in id_token:
            if not allow_stub:
                raise ValueError("Stub auth disabled — pass a real Google JWT.")
            sub, name, email = self._parse_stub(id_token)
        elif client_id:
            sub, name, email = self._verify_google_jwt(id_token, client_id)
        else:
            sub, name, email = self._parse_stub(id_token)

        existing = db.execute(
            select(UserRow).where(UserRow.google_sub == sub)
        ).scalar_one_or_none()
        if existing:
            # Refresh name/email in case Google profile changed.
            existing.name = name or existing.name
            existing.email = email or existing.email
            db.commit()
            db.refresh(existing)
            return existing

        user = UserRow(
            user_id=str(uuid.uuid4()),
            name=name,
            email=email,
            google_sub=sub,
        )
        db.add(user)
        db.commit()
        db.refresh(user)
        return user

    @staticmethod
    def _parse_stub(id_token: str) -> tuple[str, str, str]:
        try:
            sub, name, email = id_token.split("|")
        except ValueError:
            raise ValueError("Invalid id_token format (expected 'sub|name|email')")
        return sub, name, email

    @staticmethod
    def _verify_google_jwt(id_token_str: str, client_id: str) -> tuple[str, str, str]:
        # Imported lazily so dev/test installs without google-auth still work.
        try:
            from google.oauth2 import id_token as g_id_token
            from google.auth.transport import requests as g_requests
        except ImportError as e:
            raise ValueError(f"google-auth not installed: {e}")
        try:
            claims = g_id_token.verify_oauth2_token(
                id_token_str, g_requests.Request(), client_id,
            )
        except ValueError as e:
            raise ValueError(f"Invalid Google id_token: {e}")
        sub = claims.get("sub")
        if not sub:
            raise ValueError("Google JWT missing required 'sub' claim")
        return sub, claims.get("name") or "", claims.get("email") or ""

    # ─── Sessions ────────────────────────────────────────────────────────────

    @staticmethod
    def create_session(db: Session, user: UserRow) -> SessionRow:
        """Mint a fresh opaque token and persist it. 256 bits of randomness via
        secrets.token_urlsafe — long enough to be infeasible to guess. Replaces
        the old deterministic sha256(user_id+timestamp) scheme."""
        row = SessionRow(
            token=secrets.token_urlsafe(32),
            user_id=user.user_id,
            expires_at=time.time() + SESSION_TTL_SECONDS,
        )
        db.add(row)
        db.commit()
        db.refresh(row)
        return row

    @staticmethod
    def get_user_from_session(db: Session, token: Optional[str]) -> Optional[UserRow]:
        """Look up the session, validate not-expired, return the user. None if
        token missing/unknown/expired."""
        if not token:
            return None
        row = db.get(SessionRow, token)
        if not row:
            return None
        if row.expires_at < time.time():
            db.delete(row)
            db.commit()
            return None
        return db.get(UserRow, row.user_id)

    @staticmethod
    def revoke_session(db: Session, token: str) -> bool:
        result = db.execute(delete(SessionRow).where(SessionRow.token == token))
        db.commit()
        return result.rowcount > 0

    # ─── Username claim flow ─────────────────────────────────────────────────

    @staticmethod
    def validate_username(username: str) -> Optional[str]:
        """Return None if valid, else error message."""
        if not _USERNAME_RE.match(username or ""):
            return "Username must be 3-20 chars: lowercase letters, numbers, underscores"
        if username.lower() in _RESERVED_USERNAMES:
            return "That username is reserved"
        return None

    def is_username_taken(self, db: Session, username: str) -> bool:
        return db.execute(
            select(func.count()).select_from(UserRow)
            .where(func.lower(UserRow.username) == username.lower())
        ).scalar() > 0

    def find_by_username(self, db: Session, username: str) -> Optional[UserRow]:
        return db.execute(
            select(UserRow).where(func.lower(UserRow.username) == username.lower())
        ).scalar_one_or_none()

    def claim_username(self, db: Session, user: UserRow, username: str) -> UserRow:
        user.username = username
        db.add(user)
        db.commit()
        db.refresh(user)
        return user


# ─── Ranking Service ──────────────────────────────────────────────────────────

def ensure_movie_exists(db: Session, movie_id: str, meta: Optional[dict] = None) -> MovieRow:
    """Resolve a movie row, auto-creating it if the client supplied metadata.

    The seed catalog only contains the 5 hardcoded films; TMDB-sourced movies
    arrive with `tmdb-{id}` and aren't in our table yet. When the frontend
    ranks/saves/watchlist/reviews one of these, it sends the title/poster/etc
    alongside the request — we insert a row on first reference so foreign-key
    constraints hold and subsequent lookups (leaderboard, search, etc.) work.
    Without `meta` we still raise ValueError to preserve the legacy contract.
    """
    existing = db.get(MovieRow, movie_id)
    if existing:
        return existing
    if not meta or not meta.get("title"):
        raise ValueError(f"Movie {movie_id} not found")
    row = MovieRow(
        movie_id=movie_id,
        title=meta["title"],
        genre=meta.get("genre"),
        poster_url=meta.get("poster_url"),
        year=meta.get("year"),
    )
    db.add(row)
    db.flush()  # FKs in the same transaction can see it without committing
    return row


class RankingService:
    """add_ranking, user_rankings, average_score, top_movies, record_pairwise."""

    def add_ranking(self, db: Session, user_id: str, movie_id: str, score: int,
                    movie_meta: Optional[dict] = None) -> RankingRow:
        if not 1 <= score <= 10:
            raise ValueError("Score must be between 1 and 10")
        if not db.get(UserRow, user_id):
            raise ValueError(f"User {user_id} not found")
        ensure_movie_exists(db, movie_id, movie_meta)
        # Upsert: drop any existing (user, movie) row, then insert.
        db.execute(
            delete(RankingRow).where(
                RankingRow.user_id == user_id,
                RankingRow.movie_id == movie_id,
            )
        )
        row = RankingRow(user_id=user_id, movie_id=movie_id, score=score)
        db.add(row)
        db.commit()
        db.refresh(row)
        return row

    def user_rankings(self, db: Session, user_id: str,
                      limit: int = 50, offset: int = 0) -> list[RankingRow]:
        return list(db.execute(
            select(RankingRow)
            .where(RankingRow.user_id == user_id)
            .order_by(RankingRow.score.desc())
            .offset(offset).limit(limit)
        ).scalars())

    def average_score(self, db: Session, movie_id: str) -> float:
        avg = db.execute(
            select(func.avg(RankingRow.score)).where(RankingRow.movie_id == movie_id)
        ).scalar()
        return round(float(avg), 2) if avg is not None else 0.0

    def top_movies(self, db: Session, n: int = 10) -> list[tuple[MovieRow, float]]:
        rows = db.execute(
            select(MovieRow, func.avg(RankingRow.score).label("avg"))
            .join(RankingRow, RankingRow.movie_id == MovieRow.movie_id)
            .group_by(MovieRow.movie_id)
            .order_by(func.avg(RankingRow.score).desc())
            .limit(n)
        ).all()
        return [(m, round(float(avg), 2)) for m, avg in rows]

    def record_pairwise(self, db: Session, user_id: str, winner_id: str, loser_id: str) -> PairwiseRow:
        row = PairwiseRow(user_id=user_id, winner_movie_id=winner_id, loser_movie_id=loser_id)
        db.add(row)
        db.commit()
        db.refresh(row)
        return row


# ─── Feed Service ─────────────────────────────────────────────────────────────

class FeedService:
    """follow, unfollow, get_feed, follower/following counts."""

    def follow(self, db: Session, follower_id: str, followee_id: str) -> dict:
        """Create a follow edge. Returns {state: "approved"|"pending"}.
        - Public followee → state="approved", takes effect immediately.
        - Private followee → state="pending", awaits the followee's approval.
        Idempotent: re-following preserves whatever state the existing edge has."""
        if follower_id == followee_id:
            raise ValueError("Cannot follow yourself")
        followee = db.get(UserRow, followee_id)
        if not db.get(UserRow, follower_id) or not followee:
            raise ValueError("User not found")
        # No-op if already following — don't double-emit notifications.
        existing = db.execute(
            select(FollowRow).where(
                FollowRow.follower_id == follower_id,
                FollowRow.followee_id == followee_id,
            )
        ).scalar_one_or_none()
        if existing:
            return {"state": existing.state}
        state = "pending" if followee.is_private else "approved"
        db.add(FollowRow(follower_id=follower_id, followee_id=followee_id, state=state))
        # Notify the followee. Approved follows get a FOLLOW notification;
        # pending requests on private accounts get FOLLOW_REQUEST so the
        # frontend can render approve/reject controls. Either way the actor
        # info is JOINed in at read time, no stale text.
        notif_type = (
            NotificationType.FOLLOW.value
            if state == "approved"
            else NotificationType.FOLLOW_REQUEST.value
        )
        db.add(NotificationRow(
            user_id=followee_id,
            type=notif_type,
            actor_id=follower_id,
        ))
        db.commit()
        return {"state": state}

    def unfollow(self, db: Session, follower_id: str, followee_id: str) -> None:
        """Remove the edge regardless of state — works for both unfollow and
        canceling-a-pending-request from the requester side."""
        db.execute(
            delete(FollowRow).where(
                FollowRow.follower_id == follower_id,
                FollowRow.followee_id == followee_id,
            )
        )
        db.commit()

    def follower_count(self, db: Session, user_id: str) -> int:
        """Approved followers only — pending requests don't count toward the
        public number on a profile."""
        return db.execute(
            select(func.count()).select_from(FollowRow)
            .where(FollowRow.followee_id == user_id, FollowRow.state == "approved")
        ).scalar() or 0

    def following_count(self, db: Session, user_id: str) -> int:
        return db.execute(
            select(func.count()).select_from(FollowRow)
            .where(FollowRow.follower_id == user_id, FollowRow.state == "approved")
        ).scalar() or 0

    # ─── Follow-request approvals (for private accounts) ─────────────────

    def list_pending_requests(self, db: Session, user_id: str) -> list[UserRow]:
        """Users who've asked to follow {user_id} and are still pending.
        Returned UserRow objects so the API can hand back full profile dicts."""
        rows = db.execute(
            select(UserRow)
            .join(FollowRow, FollowRow.follower_id == UserRow.user_id)
            .where(FollowRow.followee_id == user_id, FollowRow.state == "pending")
            .order_by(FollowRow.created_at.desc())
        ).scalars()
        return list(rows)

    def approve_request(self, db: Session, followee_id: str, follower_id: str) -> bool:
        """Flip a pending edge to approved. Returns False if no pending edge exists.

        On approval we also delete the existing FOLLOW_REQUEST notification on
        the followee (it's resolved — no point cluttering the inbox) and emit
        a fresh FOLLOW notification so the followee sees "X followed you" the
        same way they would for a public follow."""
        row = db.execute(
            select(FollowRow).where(
                FollowRow.follower_id == follower_id,
                FollowRow.followee_id == followee_id,
                FollowRow.state == "pending",
            )
        ).scalar_one_or_none()
        if not row:
            return False
        row.state = "approved"
        # Clear the resolved request notification.
        db.execute(
            delete(NotificationRow).where(
                NotificationRow.user_id == followee_id,
                NotificationRow.actor_id == follower_id,
                NotificationRow.type == NotificationType.FOLLOW_REQUEST.value,
            )
        )
        # Emit the regular FOLLOW notification — feed-style entry, distinct
        # from the dismissed request.
        db.add(NotificationRow(
            user_id=followee_id,
            type=NotificationType.FOLLOW.value,
            actor_id=follower_id,
        ))
        db.commit()
        return True

    def reject_request(self, db: Session, followee_id: str, follower_id: str) -> bool:
        """Delete a pending edge AND the FOLLOW_REQUEST notification it spawned.
        Returns False if no pending edge exists."""
        # Clear the resolved request notification regardless of whether the
        # edge delete succeeds — same target, same action.
        db.execute(
            delete(NotificationRow).where(
                NotificationRow.user_id == followee_id,
                NotificationRow.actor_id == follower_id,
                NotificationRow.type == NotificationType.FOLLOW_REQUEST.value,
            )
        )
        result = db.execute(
            delete(FollowRow).where(
                FollowRow.follower_id == follower_id,
                FollowRow.followee_id == followee_id,
                FollowRow.state == "pending",
            )
        )
        db.commit()
        return result.rowcount > 0

    def set_privacy(self, db: Session, user_id: str, is_private: bool) -> UserRow:
        """Toggle a user's account privacy. Existing followers are kept
        regardless — only future follow attempts route to pending."""
        user = db.get(UserRow, user_id)
        if not user:
            raise ValueError(f"User {user_id} not found")
        user.is_private = bool(is_private)
        db.commit()
        db.refresh(user)
        return user

    def get_feed(self, db: Session, user_id: str,
                 limit: int = 20, offset: int = 0) -> list[RankingRow]:
        if not db.get(UserRow, user_id):
            raise ValueError(f"User {user_id} not found")
        # Only follow edges that have been approved contribute to the feed —
        # pending requests give the requester nothing to peek at.
        followee_ids = [r[0] for r in db.execute(
            select(FollowRow.followee_id).where(
                FollowRow.follower_id == user_id,
                FollowRow.state == "approved",
            )
        )]
        if not followee_ids:
            return []
        return list(db.execute(
            select(RankingRow)
            .where(RankingRow.user_id.in_(followee_ids))
            .order_by(RankingRow.ranked_at.desc())
            .offset(offset).limit(limit)
        ).scalars())


# ─── Watchlist Service ────────────────────────────────────────────────────────

class WatchlistService:
    def add(self, db: Session, user_id: str, movie_id: str, item_type: str = "catalog") -> WatchlistRow:
        if item_type not in ("catalog", "upcoming"):
            raise ValueError("item_type must be 'catalog' or 'upcoming'")
        existing = db.execute(
            select(WatchlistRow).where(
                WatchlistRow.user_id == user_id,
                WatchlistRow.movie_id == movie_id,
            )
        ).scalar_one_or_none()
        if existing:
            return existing
        row = WatchlistRow(user_id=user_id, movie_id=movie_id, item_type=item_type)
        db.add(row)
        db.commit()
        db.refresh(row)
        return row

    def remove(self, db: Session, user_id: str, movie_id: str) -> None:
        db.execute(
            delete(WatchlistRow).where(
                WatchlistRow.user_id == user_id,
                WatchlistRow.movie_id == movie_id,
            )
        )
        db.commit()

    def get(self, db: Session, user_id: str,
            limit: int = 50, offset: int = 0) -> list[str]:
        rows = db.execute(
            select(WatchlistRow.movie_id)
            .where(WatchlistRow.user_id == user_id)
            .order_by(WatchlistRow.added_at.desc())
            .offset(offset).limit(limit)
        ).all()
        return [r[0] for r in rows]


# ─── Saved-Movies Service ─────────────────────────────────────────────────────

class SavedMovieService:
    def add(self, db: Session, user_id: str, movie_id: str,
            movie_meta: Optional[dict] = None) -> None:
        ensure_movie_exists(db, movie_id, movie_meta)
        existing = db.execute(
            select(SavedRow).where(
                SavedRow.user_id == user_id,
                SavedRow.movie_id == movie_id,
            )
        ).scalar_one_or_none()
        if existing:
            return
        db.add(SavedRow(user_id=user_id, movie_id=movie_id))
        db.commit()

    def remove(self, db: Session, user_id: str, movie_id: str) -> None:
        db.execute(
            delete(SavedRow).where(
                SavedRow.user_id == user_id,
                SavedRow.movie_id == movie_id,
            )
        )
        db.commit()

    def get(self, db: Session, user_id: str,
            limit: int = 50, offset: int = 0) -> list[str]:
        rows = db.execute(
            select(SavedRow.movie_id)
            .where(SavedRow.user_id == user_id)
            .order_by(SavedRow.added_at.desc())
            .offset(offset).limit(limit)
        ).all()
        return [r[0] for r in rows]


# ─── Review Service ───────────────────────────────────────────────────────────

class ReviewService:
    def submit(self, db: Session, user_id: str, movie_id: str, rating: int, text: str,
               movie_meta: Optional[dict] = None) -> ReviewRow:
        if not db.get(UserRow, user_id):
            raise ValueError(f"User {user_id} not found")
        ensure_movie_exists(db, movie_id, movie_meta)
        if not 1 <= rating <= 10:
            raise ValueError("Rating must be between 1 and 10")
        text = (text or "").strip()
        if not text:
            raise ValueError("Review text is required")
        if len(text) > 500:
            raise ValueError("Review text must be 500 characters or less")

        existing = db.execute(
            select(ReviewRow).where(
                ReviewRow.user_id == user_id,
                ReviewRow.movie_id == movie_id,
            )
        ).scalar_one_or_none()
        if existing:
            existing.rating = rating
            existing.text = text
            existing.edited_at = time.time()
            db.add(existing)
            db.commit()
            db.refresh(existing)
            return existing

        row = ReviewRow(user_id=user_id, movie_id=movie_id, rating=rating, text=text)
        db.add(row)
        db.commit()
        db.refresh(row)
        return row

    def delete(self, db: Session, user_id: str, movie_id: str) -> bool:
        result = db.execute(
            delete(ReviewRow).where(
                ReviewRow.user_id == user_id,
                ReviewRow.movie_id == movie_id,
            )
        )
        db.commit()
        return result.rowcount > 0

    def get_for_user(self, db: Session, user_id: str,
                     limit: int = 50, offset: int = 0) -> list[ReviewRow]:
        return list(db.execute(
            select(ReviewRow)
            .where(ReviewRow.user_id == user_id)
            .order_by(func.coalesce(ReviewRow.edited_at, ReviewRow.created_at).desc())
            .offset(offset).limit(limit)
        ).scalars())

    def get_for_movie(self, db: Session, movie_id: str,
                      limit: int = 50, offset: int = 0) -> list[ReviewRow]:
        return list(db.execute(
            select(ReviewRow)
            .where(ReviewRow.movie_id == movie_id)
            .order_by(func.coalesce(ReviewRow.edited_at, ReviewRow.created_at).desc())
            .offset(offset).limit(limit)
        ).scalars())


# ─── Notification Service ────────────────────────────────────────────────────

class NotificationService:
    """List, mark-read, delete, and create notifications for a user. Auto-emit
    happens inline in other services (e.g. FeedService.follow), keeping
    callers decoupled from notification bookkeeping.

    list_for_user() returns dicts (not rows) because we LEFT JOIN the actor's
    current username/name — that way renaming an actor doesn't leave stale
    text in old notifications.
    """

    @staticmethod
    def _validate_type(type_filter: Optional[str]) -> Optional[str]:
        if type_filter is None:
            return None
        try:
            return NotificationType(type_filter).value
        except ValueError:
            valid = ", ".join(t.value for t in NotificationType)
            raise ValueError(f"Unknown notification type {type_filter!r}; expected one of: {valid}")

    def list_for_user(self, db: Session, user_id: str, *,
                      unread_only: bool = False,
                      type_filter: Optional[str] = None,
                      limit: int = 50, offset: int = 0) -> list[dict]:
        type_value = self._validate_type(type_filter)
        # LEFT JOIN keeps notifications visible even if their actor was deleted.
        actor = UserRow  # alias for readability
        stmt = (
            select(NotificationRow, actor)
            .outerjoin(actor, NotificationRow.actor_id == actor.user_id)
            .where(NotificationRow.user_id == user_id)
        )
        if unread_only:
            stmt = stmt.where(NotificationRow.read == 0)
        if type_value is not None:
            stmt = stmt.where(NotificationRow.type == type_value)
        stmt = stmt.order_by(NotificationRow.created_at.desc()).offset(offset).limit(limit)

        out = []
        for note, actor_row in db.execute(stmt):
            d = note.to_dict()
            d["actor"] = (
                {
                    "user_id":  actor_row.user_id,
                    "username": actor_row.username,
                    "name":     actor_row.name,
                }
                if actor_row else None
            )
            out.append(d)
        return out

    def unread_count(self, db: Session, user_id: str) -> int:
        return db.execute(
            select(func.count()).select_from(NotificationRow)
            .where(NotificationRow.user_id == user_id, NotificationRow.read == 0)
        ).scalar() or 0

    def mark_one_read(self, db: Session, user_id: str, notification_id: int) -> bool:
        row = db.get(NotificationRow, notification_id)
        if not row or row.user_id != user_id:
            return False
        if row.read:
            return True
        row.read = 1
        db.commit()
        return True

    def mark_all_read(self, db: Session, user_id: str) -> int:
        result = db.execute(
            select(NotificationRow)
            .where(NotificationRow.user_id == user_id, NotificationRow.read == 0)
        )
        rows = result.scalars().all()
        for r in rows:
            r.read = 1
        db.commit()
        return len(rows)

    def delete(self, db: Session, user_id: str, notification_id: int) -> bool:
        """Delete one notification. Returns False if not found or not owned."""
        row = db.get(NotificationRow, notification_id)
        if not row or row.user_id != user_id:
            return False
        db.delete(row)
        db.commit()
        return True


# ─── App (DI root) ────────────────────────────────────────────────────────────

class ReportService:
    """User-submitted moderation reports — write-only from the user's perspective.
    A real moderation queue would expose a list endpoint to admins; for now we
    just persist the row and trust that the moderator pulls them from the DB."""

    def submit(self, db: Session, reporter_id: str, target_type: str, target_id: str,
               target_label: Optional[str], reason_key: str,
               reason_label: Optional[str]) -> ReportRow:
        if not db.get(UserRow, reporter_id):
            raise ValueError(f"Reporter {reporter_id} not found")
        if not target_type or not target_id or not reason_key:
            raise ValueError("target_type, target_id, and reason_key are required")
        row = ReportRow(
            reporter_id=reporter_id,
            target_type=target_type,
            target_id=target_id,
            target_label=target_label,
            reason_key=reason_key,
            reason_label=reason_label,
        )
        db.add(row)
        db.commit()
        db.refresh(row)
        return row


class FeedLikeService:
    """Likes on feed items. item_id is whatever string the frontend uses for
    the item — could be a real rankings.id or a mock seed id like 'f-001'."""

    def toggle(self, db: Session, user_id: str, item_id: str) -> bool:
        """Returns the post-toggle liked state (True = now liked, False = now unliked)."""
        if not db.get(UserRow, user_id):
            raise ValueError(f"User {user_id} not found")
        existing = db.execute(
            select(FeedLikeRow).where(
                FeedLikeRow.user_id == user_id,
                FeedLikeRow.item_id == item_id,
            )
        ).scalar_one_or_none()
        if existing:
            db.delete(existing)
            db.commit()
            return False
        db.add(FeedLikeRow(user_id=user_id, item_id=item_id))
        db.commit()
        return True

    def list_for_user(self, db: Session, user_id: str) -> list[str]:
        """Return all item_ids this user has liked. Frontend uses this to
        rehydrate the local feedLikes map on login so the heart icons show
        as filled-in for the user's prior likes."""
        rows = db.execute(
            select(FeedLikeRow.item_id).where(FeedLikeRow.user_id == user_id)
        ).all()
        return [r[0] for r in rows]


class FeedReplyService:
    """Public replies on feed items. Mirror item_id contract from FeedLikeService."""

    MAX_BODY = 280  # matches the frontend's input maxLength

    def add(self, db: Session, user_id: str, item_id: str, body: str) -> FeedReplyRow:
        if not db.get(UserRow, user_id):
            raise ValueError(f"User {user_id} not found")
        body = (body or "").strip()
        if not body:
            raise ValueError("Reply body cannot be empty")
        if len(body) > self.MAX_BODY:
            raise ValueError(f"Reply body must be {self.MAX_BODY} chars or less")
        row = FeedReplyRow(user_id=user_id, item_id=item_id, body=body)
        db.add(row)
        db.commit()
        db.refresh(row)
        return row

    def list_for_item(self, db: Session, item_id: str, *, limit: int = 50) -> list[dict]:
        """Replies on one item, oldest first, with the actor JOINed for display."""
        stmt = (
            select(FeedReplyRow, UserRow)
            .join(UserRow, FeedReplyRow.user_id == UserRow.user_id)
            .where(FeedReplyRow.item_id == item_id)
            .order_by(FeedReplyRow.created_at.asc())
            .limit(limit)
        )
        out = []
        for reply, user in db.execute(stmt):
            d = reply.to_dict()
            d["user"] = {
                "user_id":  user.user_id,
                "username": user.username,
                "name":     user.name,
            }
            out.append(d)
        return out


class RecordService:
    """CRUD over the flexible, Airtable-shaped `records` table.

    Every record is `{id, createdTime, fields}` where `fields` is a free-form
    JSON object. Tables are created implicitly the first time a record is
    written to a given table name — there's no schema to define up front, which
    is what lets a non-technical user run data entry through an Airtable-style
    tool while Claude instances read/write the same rows over the API token.
    """

    # Airtable record ids look like "rec" + 14 base62 chars. We use hex (a
    # subset of base62) so the shape matches and clients that validate the
    # "rec" prefix stay happy.
    @staticmethod
    def _gen_id() -> str:
        return "rec" + secrets.token_hex(7)  # 14 hex chars

    def list_tables(self, db: Session) -> list[dict]:
        """Distinct table names with a record count each — a lightweight schema
        listing so a client can discover what tables exist."""
        rows = db.execute(
            select(RecordRow.table_name, func.count(RecordRow.id))
            .group_by(RecordRow.table_name)
            .order_by(RecordRow.table_name)
        ).all()
        return [{"name": name, "record_count": int(count)} for name, count in rows]

    def list_records(self, db: Session, table: str,
                     limit: int = 100, offset: int = 0) -> list[RecordRow]:
        return list(db.execute(
            select(RecordRow)
            .where(RecordRow.table_name == table)
            .order_by(RecordRow.created_at.desc(), RecordRow.id)
            .offset(offset).limit(limit)
        ).scalars())

    def count(self, db: Session, table: str) -> int:
        return db.execute(
            select(func.count()).select_from(RecordRow)
            .where(RecordRow.table_name == table)
        ).scalar() or 0

    def get_record(self, db: Session, table: str, record_id: str) -> Optional[RecordRow]:
        row = db.get(RecordRow, record_id)
        if not row or row.table_name != table:
            return None
        return row

    def create_records(self, db: Session, table: str,
                       fields_list: list[dict]) -> list[RecordRow]:
        """Insert one or more records into `table`. Each entry is a `fields`
        dict. Returns the created rows in input order."""
        if not table or not table.strip():
            raise ValueError("table name is required")
        created: list[RecordRow] = []
        for fields in fields_list:
            if not isinstance(fields, dict):
                raise ValueError("each record's 'fields' must be an object")
            row = RecordRow(id=self._gen_id(), table_name=table, fields=fields)
            db.add(row)
            created.append(row)
        db.commit()
        for row in created:
            db.refresh(row)
        return created

    def update_record(self, db: Session, table: str, record_id: str,
                      fields: dict, *, replace: bool = False) -> Optional[RecordRow]:
        """PATCH (replace=False) merges the given fields into the existing
        object; PUT (replace=True) swaps the whole fields object. Returns None
        if the record doesn't exist in this table."""
        if not isinstance(fields, dict):
            raise ValueError("'fields' must be an object")
        row = self.get_record(db, table, record_id)
        if not row:
            return None
        if replace:
            row.fields = fields
        else:
            merged = dict(row.fields or {})
            merged.update(fields)
            row.fields = merged
        row.updated_at = time.time()
        db.commit()
        db.refresh(row)
        return row

    def delete_record(self, db: Session, table: str, record_id: str) -> bool:
        row = self.get_record(db, table, record_id)
        if not row:
            return False
        db.delete(row)
        db.commit()
        return True


class App:
    """Holds the service singletons. They're stateless wrt persistence — all
    state lives in the SQLAlchemy session passed through each call."""

    def __init__(self):
        self.auth                  = AuthService()
        self.ranking_service       = RankingService()
        self.feed_service          = FeedService()
        self.watchlist_service     = WatchlistService()
        self.saved_service         = SavedMovieService()
        self.review_service        = ReviewService()
        self.notification_service  = NotificationService()
        self.report_service        = ReportService()
        self.feed_like_service     = FeedLikeService()
        self.feed_reply_service    = FeedReplyService()
        self.record_service        = RecordService()

    def delete_account(self, db: Session, user_id: str) -> None:
        """Cascade-delete a user and every row that references them.

        Done explicitly (not via SQLAlchemy ORM cascade) because the rows
        live across multiple tables and we want a single transaction. Order
        matters: child rows first, user last, so FK constraints stay
        satisfied throughout. Notifications are deleted on both the
        recipient and actor sides — leaving an actor orphan would crash
        the feed renderer next time someone fetched it.
        """
        if not db.get(UserRow, user_id):
            raise ValueError(f"User {user_id} not found")
        db.execute(delete(SessionRow).where(SessionRow.user_id == user_id))
        db.execute(delete(RankingRow).where(RankingRow.user_id == user_id))
        db.execute(delete(PairwiseRow).where(PairwiseRow.user_id == user_id))
        db.execute(delete(WatchlistRow).where(WatchlistRow.user_id == user_id))
        db.execute(delete(SavedRow).where(SavedRow.user_id == user_id))
        db.execute(delete(StreamPlaybackRow).where(StreamPlaybackRow.user_id == user_id))
        db.execute(delete(ReviewRow).where(ReviewRow.user_id == user_id))
        db.execute(delete(FollowRow).where(
            (FollowRow.follower_id == user_id) | (FollowRow.followee_id == user_id)
        ))
        db.execute(delete(NotificationRow).where(
            (NotificationRow.user_id == user_id) | (NotificationRow.actor_id == user_id)
        ))
        db.execute(delete(UserRow).where(UserRow.user_id == user_id))
        db.commit()

    def seed_movies(self, db: Session, movies: list[MovieRow]) -> None:
        """Insert missing movies; fill poster_url on existing rows where it is null."""
        for m in movies:
            if not db.get(MovieRow, m.movie_id):
                db.add(m)
        db.commit()
        self.backfill_movie_posters(db, movies)

    def backfill_movie_posters(self, db: Session, movies: list[MovieRow]) -> None:
        """Fill poster_url on existing rows where it is null. Never inserts, so deleted movies stay deleted."""
        for m in movies:
            row = db.get(MovieRow, m.movie_id)
            if row and row.poster_url is None and m.poster_url:
                row.poster_url = m.poster_url
        db.commit()
