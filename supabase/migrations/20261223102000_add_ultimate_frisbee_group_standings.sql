-- Add Ultimate Frisbee to group_standings goal-based scoring sports.
CREATE OR REPLACE VIEW public.group_standings
WITH (security_invoker = true)
AS
WITH match_totals AS (
    SELECT
        m.id AS match_id,
        m.tournament_id,
        m.group_label,
        lower(trim(COALESCE(m.sport_type, ''))) AS sport_key,
        m.participants->0->>'name' AS team1_name,
        m.participants->1->>'name' AS team2_name,
        COALESCE((m.scores->>'walkover')::boolean, false) AS is_walkover,
        (m.scores->>'winner_index')::int AS walkover_winner_idx,
        CASE
            WHEN COALESCE((m.scores->>'walkover')::boolean, false) THEN 0
            WHEN lower(trim(COALESCE(m.sport_type, ''))) IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN 0
            ELSE COALESCE(
                (m.scores->'final_sets'->0)::int,
                (
                    SELECT COUNT(*)::int
                    FROM jsonb_array_elements(COALESCE(m.scores->'tennis'->'sets', m.scores->'sets', '[]'::jsonb)) AS s
                    WHERE COALESCE((s->>'home')::int, (s->>'team1')::int, 0) > COALESCE((s->>'away')::int, (s->>'team2')::int, 0)
                ),
                0
            )
        END AS team1_sets,
        CASE
            WHEN COALESCE((m.scores->>'walkover')::boolean, false) THEN 0
            WHEN lower(trim(COALESCE(m.sport_type, ''))) IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN 0
            ELSE COALESCE(
                (m.scores->'final_sets'->1)::int,
                (
                    SELECT COUNT(*)::int
                    FROM jsonb_array_elements(COALESCE(m.scores->'tennis'->'sets', m.scores->'sets', '[]'::jsonb)) AS s
                    WHERE COALESCE((s->>'away')::int, (s->>'team2')::int, 0) > COALESCE((s->>'home')::int, (s->>'team1')::int, 0)
                ),
                0
            )
        END AS team2_sets,
        CASE
            WHEN COALESCE((m.scores->>'walkover')::boolean, false) THEN 0
            WHEN lower(trim(COALESCE(m.sport_type, ''))) IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN COALESCE(
                (m.scores->'current'->>'home')::int,
                (m.scores->'football'->'goals'->0)::int,
                (m.scores->'basketball'->>'home')::int,
                (m.scores->'final_sets'->0)::int,
                0
            )
            ELSE COALESCE(
                (
                    SELECT SUM(COALESCE((s->>'team1')::int, (s->>'home')::int, 0))::int
                    FROM jsonb_array_elements(COALESCE(m.scores->'final_history', m.scores->'tennis'->'sets', m.scores->'sets', '[]'::jsonb)) AS s
                ),
                (m.scores->'current'->>'home')::int,
                0
            )
        END AS team1_points,
        CASE
            WHEN COALESCE((m.scores->>'walkover')::boolean, false) THEN 0
            WHEN lower(trim(COALESCE(m.sport_type, ''))) IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN COALESCE(
                (m.scores->'current'->>'away')::int,
                (m.scores->'football'->'goals'->1)::int,
                (m.scores->'basketball'->>'away')::int,
                (m.scores->'final_sets'->1)::int,
                0
            )
            ELSE COALESCE(
                (
                    SELECT SUM(COALESCE((s->>'team2')::int, (s->>'away')::int, 0))::int
                    FROM jsonb_array_elements(COALESCE(m.scores->'final_history', m.scores->'tennis'->'sets', m.scores->'sets', '[]'::jsonb)) AS s
                ),
                (m.scores->'current'->>'away')::int,
                0
            )
        END AS team2_points
    FROM public.matches m
    WHERE m.status = 'completed' AND m.group_label IS NOT NULL
),
team_stats AS (
    SELECT
        tournament_id,
        group_label,
        sport_key,
        team1_name AS team_name,
        CASE
            WHEN is_walkover THEN CASE WHEN walkover_winner_idx = 0 THEN 1 ELSE 0 END
            WHEN sport_key IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN CASE WHEN team1_points > team2_points THEN 1 ELSE 0 END
            ELSE CASE WHEN team1_sets > team2_sets THEN 1 ELSE 0 END
        END AS is_win,
        CASE
            WHEN is_walkover THEN 0
            WHEN sport_key IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN CASE WHEN team1_points = team2_points THEN 1 ELSE 0 END
            ELSE 0
        END AS is_draw,
        CASE
            WHEN is_walkover THEN CASE WHEN walkover_winner_idx = 1 THEN 1 ELSE 0 END
            WHEN sport_key IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN CASE WHEN team1_points < team2_points THEN 1 ELSE 0 END
            ELSE CASE WHEN team1_sets < team2_sets THEN 1 ELSE 0 END
        END AS is_loss,
        team1_sets AS sets_won,
        team2_sets AS sets_lost,
        team1_points AS points_for,
        team2_points AS points_against
    FROM match_totals
    UNION ALL
    SELECT
        tournament_id,
        group_label,
        sport_key,
        team2_name AS team_name,
        CASE
            WHEN is_walkover THEN CASE WHEN walkover_winner_idx = 1 THEN 1 ELSE 0 END
            WHEN sport_key IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN CASE WHEN team2_points > team1_points THEN 1 ELSE 0 END
            ELSE CASE WHEN team2_sets > team1_sets THEN 1 ELSE 0 END
        END AS is_win,
        CASE
            WHEN is_walkover THEN 0
            WHEN sport_key IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN CASE WHEN team2_points = team1_points THEN 1 ELSE 0 END
            ELSE 0
        END AS is_draw,
        CASE
            WHEN is_walkover THEN CASE WHEN walkover_winner_idx = 0 THEN 1 ELSE 0 END
            WHEN sport_key IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee', 'basketball') THEN CASE WHEN team2_points < team1_points THEN 1 ELSE 0 END
            ELSE CASE WHEN team2_sets < team1_sets THEN 1 ELSE 0 END
        END AS is_loss,
        team2_sets AS sets_won,
        team1_sets AS sets_lost,
        team2_points AS points_for,
        team1_points AS points_against
    FROM match_totals
)
SELECT
    tournament_id,
    group_label,
    team_name,
    COUNT(*) AS played,
    SUM(is_win) AS wins,
    SUM(is_draw) AS draws,
    SUM(is_loss) AS losses,
    SUM(
        CASE
            WHEN sport_key IN ('football', 'futsal', 'ultimate frisbee', 'ultimate_frisbee') THEN (is_win * 3 + is_draw)
            ELSE (is_win * 2 + is_draw)
        END
    ) AS points,
    SUM(sets_won) AS total_sets_won,
    SUM(sets_lost) AS total_sets_lost,
    SUM(points_for) AS points_for,
    SUM(points_against) AS points_against,
    SUM(points_for) - SUM(points_against) AS point_diff
FROM team_stats
GROUP BY tournament_id, group_label, team_name
ORDER BY points DESC, wins DESC, (SUM(sets_won) - SUM(sets_lost)) DESC, (SUM(points_for) - SUM(points_against)) DESC;

GRANT SELECT ON public.group_standings TO anon, authenticated;
