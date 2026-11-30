from __future__ import annotations

from collections.abc import Sequence

from alembic import op
import sqlalchemy as sa

revision: str = "20261130_0008"
down_revision: str | None = "20261124_0007"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column(
        "health_workout_route_exports",
        sa.Column("parts", sa.Integer(), nullable=True),
    )
    op.execute(
        """
        UPDATE health_workout_route_exports
        SET parts = (
            SELECT MAX(receipt.part)
            FROM health_workout_route_exports AS receipt
            WHERE receipt.workspace_id = health_workout_route_exports.workspace_id
                AND receipt.device_id = health_workout_route_exports.device_id
                AND receipt.route_id = health_workout_route_exports.route_id
                AND receipt.export_id = health_workout_route_exports.export_id
        )
        """
    )
    op.add_column(
        "health_workout_route_parts",
        sa.Column("point_count", sa.Integer(), nullable=True),
    )
    if op.get_bind().dialect.name == "sqlite":
        op.execute("UPDATE health_workout_route_parts SET point_count = json_array_length(points)")
    else:
        op.execute("UPDATE health_workout_route_parts SET point_count = jsonb_array_length(points)")
    op.create_table(
        "health_workout_route_deletion_exports",
        sa.Column("workspace_id", sa.String(length=64), nullable=False),
        sa.Column("device_id", sa.String(length=128), nullable=False),
        sa.Column("export_id", sa.String(length=36), nullable=False),
        sa.Column("content_hash", sa.String(length=64), nullable=False),
        sa.Column("created_at", sa.DateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(["device_id"], ["devices.device_id"], ondelete="CASCADE"),
        sa.ForeignKeyConstraint(["workspace_id"], ["workspaces.id"], ondelete="CASCADE"),
        sa.PrimaryKeyConstraint("workspace_id", "device_id", "export_id"),
    )


def downgrade() -> None:
    op.drop_table("health_workout_route_deletion_exports")
    op.drop_column("health_workout_route_parts", "point_count")
    op.drop_column("health_workout_route_exports", "parts")
