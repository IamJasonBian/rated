"""Add stream_playbacks table

Revision ID: d7a1c3e5f902
Revises: c5e7a91d4b22
Create Date: 2026-12-07 00:00:00.000000

"""
from typing import Sequence, Union

from alembic import op
import sqlalchemy as sa


# revision identifiers, used by Alembic.
revision: str = "d7a1c3e5f902"
down_revision: Union[str, None] = "c5e7a91d4b22"
branch_labels: Union[str, Sequence[str], None] = None
depends_on: Union[str, Sequence[str], None] = None


def upgrade() -> None:
    op.create_table(
        "stream_playbacks",
        sa.Column("id", sa.Integer(), primary_key=True, autoincrement=True),
        sa.Column("user_id", sa.String(), sa.ForeignKey("users.user_id"), nullable=False),
        sa.Column("info_hash", sa.String(), nullable=False),
        sa.Column("movie_id", sa.String(), nullable=False),
        sa.Column("movie_title", sa.String(), nullable=False),
        sa.Column("poster_url", sa.String(), nullable=True),
        sa.Column("imdb_id", sa.String(), nullable=True),
        sa.Column("release_name", sa.String(), nullable=False),
        sa.Column("quality", sa.String(), nullable=False),
        sa.Column("bucket", sa.String(), nullable=False),
        sa.Column("size", sa.String(), nullable=True),
        sa.Column("file_idx", sa.Integer(), nullable=True),
        sa.Column("started_at", sa.Float(), nullable=False),
        sa.UniqueConstraint("user_id", "info_hash", name="uq_stream_playbacks_user_hash"),
    )
    op.create_index("ix_stream_playbacks_user_id", "stream_playbacks", ["user_id"])


def downgrade() -> None:
    op.drop_index("ix_stream_playbacks_user_id", table_name="stream_playbacks")
    op.drop_table("stream_playbacks")
