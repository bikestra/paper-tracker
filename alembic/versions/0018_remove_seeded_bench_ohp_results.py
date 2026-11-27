"""Remove the synthetic BENCH_PRESS/OVERHEAD_PRESS results seeded by 0010.

Migration 0010 seeded 6 workouts (3 A-day, 3 B-day) with fabricated weights
for GPT context when exercise tracking first launched. The SQUAT/DEADLIFT/
PENDLAY_ROW/PULL_UP entries from that seed read fine, but the BENCH_PRESS and
OVERHEAD_PRESS numbers are noisy/unrealistic compared to what followed once
real workouts started - remove just those two exercises' seeded results,
dated on or before 2026-02-18 (the last of the 6 seeded sessions), leaving
the rest of those same seeded workouts (and their other exercises) intact.

Revision ID: 0018_remove_seeded_bench_ohp_results
Revises: 0017_add_casual_reading_category
Create Date: 2026-11-27
"""

from alembic import op

# revision identifiers, used by Alembic.
revision = "0018_remove_seeded_bench_ohp_results"
down_revision = "0017_add_casual_reading_category"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.execute("""
        DELETE FROM exercise_results
        WHERE exercise_type IN ('BENCH_PRESS', 'OVERHEAD_PRESS')
          AND workout_id IN (
              SELECT id FROM workouts WHERE started_at < '2026-02-19 00:00:00+00:00'
          )
    """)


def downgrade() -> None:
    # Data migration - the exact seeded rows (fabricated weights/reps/rir) are
    # not reconstructible from anything else in the schema. Cannot be undone.
    pass
