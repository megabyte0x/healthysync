from __future__ import annotations

from collections.abc import Sequence

from alembic import op
import sqlalchemy as sa
from sqlalchemy.dialects.postgresql import JSONB

revision: str = "20261124_0007"
down_revision: str | None = "20261118_0006"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    points_type = sa.JSON().with_variant(JSONB, "postgresql")
    op.create_table(
        "health_workout_routes",
        sa.Column("workspace_id", sa.String(length=64), nullable=False),
        sa.Column("device_id", sa.String(length=128), nullable=False),
        sa.Column("route_id", sa.String(length=256), nullable=False),
        sa.Column("workout_id", sa.String(length=256), nullable=False),
        sa.Column("start_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("end_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("source_name", sa.String(length=256), nullable=True),
        sa.Column("points", points_type, nullable=False),
        sa.Column("export_id", sa.String(length=36), nullable=False),
        sa.Column("export_started_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("updated_at", sa.DateTime(timezone=True), nullable=False),
        sa.CheckConstraint("end_at >= start_at", name="ck_health_workout_routes_time_order"),
        sa.ForeignKeyConstraint(["device_id"], ["devices.device_id"], ondelete="CASCADE"),
        sa.ForeignKeyConstraint(["workspace_id"], ["workspaces.id"], ondelete="CASCADE"),
        sa.PrimaryKeyConstraint("workspace_id", "device_id", "route_id"),
    )
    op.create_index(
        "ix_health_workout_routes_workspace_workout",
        "health_workout_routes",
        ["workspace_id", "workout_id"],
    )
    op.create_index(
        "ix_health_workout_routes_device_workout",
        "health_workout_routes",
        ["device_id", "workout_id"],
    )

    op.create_table(
        "health_workout_route_parts",
        sa.Column("workspace_id", sa.String(length=64), nullable=False),
        sa.Column("device_id", sa.String(length=128), nullable=False),
        sa.Column("route_id", sa.String(length=256), nullable=False),
        sa.Column("export_id", sa.String(length=36), nullable=False),
        sa.Column("part", sa.Integer(), nullable=False),
        sa.Column("parts", sa.Integer(), nullable=False),
        sa.Column("workout_id", sa.String(length=256), nullable=False),
        sa.Column("start_at", sa.DateTime(timezone=True), nullable=True),
        sa.Column("end_at", sa.DateTime(timezone=True), nullable=True),
        sa.Column("source_name", sa.String(length=256), nullable=True),
        sa.Column("points", points_type, nullable=False),
        sa.Column("received_at", sa.DateTime(timezone=True), nullable=False),
        sa.CheckConstraint("part >= 1 AND part <= parts", name="ck_health_workout_route_parts_part_range"),
        sa.CheckConstraint("parts >= 1", name="ck_health_workout_route_parts_parts_positive"),
        sa.CheckConstraint("end_at >= start_at", name="ck_health_workout_route_parts_time_order"),
        sa.ForeignKeyConstraint(["device_id"], ["devices.device_id"], ondelete="CASCADE"),
        sa.ForeignKeyConstraint(["workspace_id"], ["workspaces.id"], ondelete="CASCADE"),
        sa.PrimaryKeyConstraint("workspace_id", "device_id", "route_id", "export_id", "part"),
    )
    op.create_index(
        "ix_health_workout_route_parts_received",
        "health_workout_route_parts",
        ["workspace_id", "device_id", "route_id", "export_id"],
    )
    op.create_table(
        "health_workout_route_exports",
        sa.Column("workspace_id", sa.String(length=64), nullable=False),
        sa.Column("device_id", sa.String(length=128), nullable=False),
        sa.Column("route_id", sa.String(length=256), nullable=False),
        sa.Column("export_id", sa.String(length=36), nullable=False),
        sa.Column("part", sa.Integer(), nullable=False),
        sa.Column("content_hash", sa.String(length=64), nullable=False),
        sa.ForeignKeyConstraint(["device_id"], ["devices.device_id"], ondelete="CASCADE"),
        sa.ForeignKeyConstraint(["workspace_id"], ["workspaces.id"], ondelete="CASCADE"),
        sa.PrimaryKeyConstraint("workspace_id", "device_id", "route_id", "export_id", "part"),
    )


def downgrade() -> None:
    op.drop_table("health_workout_route_exports")
    op.drop_index("ix_health_workout_route_parts_received", table_name="health_workout_route_parts")
    op.drop_table("health_workout_route_parts")
    op.drop_index("ix_health_workout_routes_device_workout", table_name="health_workout_routes")
    op.drop_index("ix_health_workout_routes_workspace_workout", table_name="health_workout_routes")
    op.drop_table("health_workout_routes")
