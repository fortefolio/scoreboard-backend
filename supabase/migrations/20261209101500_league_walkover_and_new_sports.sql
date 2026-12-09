-- Support League-only standings (draws, points, Football/Futsal/Basketball scores),
-- Walkover (W.O.) results, and 4 new sports (Pickleball, Badminton, Table Tennis, Futsal).

-- 1. Update update_match_score() to route Pickleball, Badminton, and Table Tennis
--    through calculate_volleyball_score() with sport-specific rule defaults.
CREATE OR REPLACE FUNCTION public.update_match_score()
RETURNS TRIGGER AS $$
DECLARE
    v_match RECORD;
    v_tournament RECORD;
    v_scores JSONB;
    v_rules JSONB := '{}'::jsonb;
    v_event_type TEXT;
    v_side TEXT;
    v_sport_key TEXT;
    v_result JSONB;
    v_match_won BOOLEAN := FALSE;
    v_period_val TEXT;
    v_is_running BOOLEAN;
    v_elapsed_sec INT;
    v_started_at BIGINT;
BEGIN
    SELECT * INTO v_match FROM public.matches WHERE id = NEW.match_id;
    IF NOT FOUND THEN RETURN NEW; END IF;

    IF v_match.tournament_id IS NOT NULL THEN
        SELECT * INTO v_tournament FROM public.tournaments WHERE id = v_match.tournament_id;
        IF FOUND AND v_tournament.settings IS NOT NULL THEN
            IF v_tournament.settings->'default' IS NOT NULL THEN
                v_rules := v_rules || (v_tournament.settings->'default');
            END IF;
            IF v_match.round_number IS NOT NULL AND v_tournament.settings->'overrides'->(v_match.round_number::TEXT) IS NOT NULL THEN
                v_rules := v_rules || (v_tournament.settings->'overrides'->(v_match.round_number::TEXT));
            END IF;
        END IF;
    END IF;
    IF v_match.settings IS NOT NULL THEN
        v_rules := v_rules || v_match.settings;
    END IF;

    v_sport_key := replace(lower(trim(COALESCE(v_match.sport_type, 'generic'))), ' ', '_');
    v_rules := jsonb_build_object('sport_type', COALESCE(v_match.sport_type, 'generic')) || v_rules;
    v_scores := COALESCE(v_match.scores, '{}'::jsonb);
    v_event_type := NEW.event_data->>'type';

    IF v_event_type = 'clock_toggle' THEN
        v_is_running := COALESCE((NEW.event_data->>'is_running')::BOOLEAN, FALSE);
        v_elapsed_sec := COALESCE((NEW.event_data->>'elapsed_seconds')::INT, (v_scores->'football'->>'elapsed_seconds')::INT, 0);
        v_started_at := (NEW.event_data->>'timer_started_at')::BIGINT;

        IF NOT (v_scores ? 'football') THEN
            v_scores := jsonb_set(v_scores, '{football}', '{"goals": [0,0], "period": "1ª Parte", "elapsed_seconds": 0, "is_clock_running": false}'::jsonb);
        END IF;

        v_scores := jsonb_set(v_scores, '{football,is_clock_running}', to_jsonb(v_is_running));
        v_scores := jsonb_set(v_scores, '{football,elapsed_seconds}', to_jsonb(v_elapsed_sec));
        IF v_started_at IS NOT NULL THEN
            v_scores := jsonb_set(v_scores, '{football,clock_started_at}', to_jsonb(v_started_at));
        ELSE
            v_scores := v_scores #- '{football,clock_started_at}';
        END IF;

        UPDATE public.matches SET scores = v_scores, updated_at = NOW() WHERE id = NEW.match_id;
        RETURN NEW;
    END IF;

    IF v_event_type = 'period_change' THEN
        v_period_val := COALESCE(NEW.event_data->>'period', '1ª Parte');
        v_elapsed_sec := COALESCE((NEW.event_data->>'elapsed_seconds')::INT, (v_scores->'football'->>'elapsed_seconds')::INT, 0);

        IF NOT (v_scores ? 'football') THEN
            v_scores := jsonb_set(v_scores, '{football}', '{"goals": [0,0], "period": "1ª Parte", "elapsed_seconds": 0, "is_clock_running": false}'::jsonb);
        END IF;

        v_scores := jsonb_set(v_scores, '{football,period}', to_jsonb(v_period_val));
        v_scores := jsonb_set(v_scores, '{football,elapsed_seconds}', to_jsonb(v_elapsed_sec));
        v_scores := jsonb_set(v_scores, '{football,is_clock_running}', 'false'::jsonb);
        v_scores := v_scores #- '{football,clock_started_at}';

        UPDATE public.matches SET scores = v_scores, updated_at = NOW() WHERE id = NEW.match_id;
        RETURN NEW;
    END IF;

    IF v_event_type = 'undo' AND v_match.status != 'completed' THEN
        RETURN NEW;
    END IF;

    IF v_event_type IN ('point_won', 'score', 'goal', 'point_scored') THEN
        v_side := NEW.event_data->>'side';
        IF v_side IS NULL THEN RETURN NEW; END IF;

        CASE v_sport_key
            WHEN 'tennis', 'padel' THEN
                IF NOT (v_scores ? 'tennis') THEN
                    v_scores := jsonb_set(v_scores, '{tennis}', '{"points": [0,0], "games": [0,0], "sets": [], "current_set": 1, "is_tiebreak": false}'::jsonb);
                END IF;
                IF v_sport_key = 'padel' AND NOT (v_rules ? 'no_ad') THEN
                    v_rules := jsonb_set(v_rules, '{no_ad}', 'true'::jsonb);
                END IF;
                v_result := public.calculate_tennis_score(v_scores, (CASE WHEN v_side = 'home' THEN 0 ELSE 1 END), v_rules);
                v_match_won := COALESCE((v_result->>'match_won')::BOOLEAN, FALSE);
                v_scores := v_scores || v_result;

            WHEN 'volleyball', 'beach_volleyball', 'pickleball', 'badminton', 'table_tennis' THEN
                IF v_sport_key = 'pickleball' THEN
                    IF NOT (v_rules ? 'points_per_set') THEN v_rules := jsonb_set(v_rules, '{points_per_set}', '11'::jsonb); END IF;
                    IF NOT (v_rules ? 'deciding_set_points') THEN v_rules := jsonb_set(v_rules, '{deciding_set_points}', '11'::jsonb); END IF;
                    IF NOT (v_rules ? 'max_sets') THEN v_rules := jsonb_set(v_rules, '{max_sets}', '3'::jsonb); END IF;
                ELSIF v_sport_key = 'badminton' THEN
                    IF NOT (v_rules ? 'points_per_set') THEN v_rules := jsonb_set(v_rules, '{points_per_set}', '21'::jsonb); END IF;
                    IF NOT (v_rules ? 'deciding_set_points') THEN v_rules := jsonb_set(v_rules, '{deciding_set_points}', '21'::jsonb); END IF;
                    IF NOT (v_rules ? 'point_cap') THEN v_rules := jsonb_set(v_rules, '{point_cap}', '30'::jsonb); END IF;
                    IF NOT (v_rules ? 'max_sets') THEN v_rules := jsonb_set(v_rules, '{max_sets}', '3'::jsonb); END IF;
                ELSIF v_sport_key = 'table_tennis' THEN
                    IF NOT (v_rules ? 'points_per_set') THEN v_rules := jsonb_set(v_rules, '{points_per_set}', '11'::jsonb); END IF;
                    IF NOT (v_rules ? 'deciding_set_points') THEN v_rules := jsonb_set(v_rules, '{deciding_set_points}', '11'::jsonb); END IF;
                    IF NOT (v_rules ? 'max_sets') THEN v_rules := jsonb_set(v_rules, '{max_sets}', '5'::jsonb); END IF;
                END IF;
                v_result := public.calculate_volleyball_score(v_scores, v_side, v_rules);
                v_match_won := COALESCE((v_result->>'match_won')::BOOLEAN, FALSE);
                v_scores := v_scores || v_result;

            WHEN 'basketball' THEN
                v_scores := jsonb_set(v_scores, ARRAY['current', v_side],
                    ((COALESCE((v_scores->'current'->>v_side)::INT, 0) + COALESCE((NEW.event_data->>'points')::INT, 1))::TEXT)::jsonb);

            ELSE
                -- Football, Futsal, and generic goal/point sports
                v_scores := jsonb_set(v_scores, ARRAY['current', v_side],
                    ((COALESCE((v_scores->'current'->>v_side)::INT, 0) + 1)::TEXT)::jsonb);
        END CASE;
    END IF;

    IF v_match_won AND v_match.status != 'completed' THEN
        UPDATE public.matches SET status = 'completed', scores = v_scores, updated_at = NOW() WHERE id = NEW.match_id;
        PERFORM public.advance_tournament_match(NEW.match_id);
    ELSE
        UPDATE public.matches SET scores = v_scores, updated_at = NOW() WHERE id = NEW.match_id;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- 2. Upgrade group_standings view for Football/Futsal/Basketball, Draws, League Points, and Walkovers
DROP VIEW IF EXISTS public.group_standings;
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
            WHEN lower(trim(COALESCE(m.sport_type, ''))) IN ('football', 'futsal', 'basketball') THEN 0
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
            WHEN lower(trim(COALESCE(m.sport_type, ''))) IN ('football', 'futsal', 'basketball') THEN 0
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
            WHEN lower(trim(COALESCE(m.sport_type, ''))) IN ('football', 'futsal', 'basketball') THEN COALESCE(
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
            WHEN lower(trim(COALESCE(m.sport_type, ''))) IN ('football', 'futsal', 'basketball') THEN COALESCE(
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
            WHEN sport_key IN ('football', 'futsal', 'basketball') THEN CASE WHEN team1_points > team2_points THEN 1 ELSE 0 END
            ELSE CASE WHEN team1_sets > team2_sets THEN 1 ELSE 0 END
        END AS is_win,
        CASE
            WHEN is_walkover THEN 0
            WHEN sport_key IN ('football', 'futsal', 'basketball') THEN CASE WHEN team1_points = team2_points THEN 1 ELSE 0 END
            ELSE 0
        END AS is_draw,
        CASE
            WHEN is_walkover THEN CASE WHEN walkover_winner_idx = 1 THEN 1 ELSE 0 END
            WHEN sport_key IN ('football', 'futsal', 'basketball') THEN CASE WHEN team1_points < team2_points THEN 1 ELSE 0 END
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
            WHEN sport_key IN ('football', 'futsal', 'basketball') THEN CASE WHEN team2_points > team1_points THEN 1 ELSE 0 END
            ELSE CASE WHEN team2_sets > team1_sets THEN 1 ELSE 0 END
        END AS is_win,
        CASE
            WHEN is_walkover THEN 0
            WHEN sport_key IN ('football', 'futsal', 'basketball') THEN CASE WHEN team2_points = team1_points THEN 1 ELSE 0 END
            ELSE 0
        END AS is_draw,
        CASE
            WHEN is_walkover THEN CASE WHEN walkover_winner_idx = 0 THEN 1 ELSE 0 END
            WHEN sport_key IN ('football', 'futsal', 'basketball') THEN CASE WHEN team2_points < team1_points THEN 1 ELSE 0 END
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
            WHEN sport_key IN ('football', 'futsal') THEN (is_win * 3 + is_draw)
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
