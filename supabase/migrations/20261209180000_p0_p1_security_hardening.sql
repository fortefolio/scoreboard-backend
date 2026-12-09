-- ============================================================================
-- Migration: P0 & P1 Full-Codebase Security Audit Hardening
-- ============================================================================

-- 1. [P0] Harden advance_tournament_match(UUID):
--    - Restrict direct RPC calls from anon/authenticated
--    - Require trigger context or service_role
--    - Use empty search_path and FOR UPDATE row locks
--    - Skip league-only tournaments in bracket advancement
CREATE OR REPLACE FUNCTION public.advance_tournament_match(p_match_id UUID)
RETURNS VOID AS $$
DECLARE
    v_match RECORD;
    v_tournament RECORD;
    v_tournament_type TEXT;
    v_sets JSONB;
    v_s JSONB;
    v_p1_sets INT := 0;
    v_p2_sets INT := 0;
    v_winner_idx INT;
    v_loser_idx INT;
    v_winner JSONB;
    v_loser JSONB;
    v_next_round INT;
    v_next_order INT;
    v_slot_idx INT;
    v_next_match RECORD;
    v_losers_round INT;
    v_losers_order INT;
    v_losers_match RECORD;
    v_grand_final RECORD;
    v_updated_participants JSONB;
    v_is_dropping_in BOOLEAN;
BEGIN
    IF pg_trigger_depth() = 0
       AND current_setting('role', true) IS DISTINCT FROM 'service_role' THEN
        RAISE EXCEPTION 'Unauthorized: advance_tournament_match can only be invoked by triggers or service_role';
    END IF;

    SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND OR v_match.tournament_id IS NULL OR v_match.group_label IS NOT NULL THEN
        RETURN;
    END IF;

    SELECT * INTO v_tournament FROM public.tournaments WHERE id = v_match.tournament_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;

    v_tournament_type := COALESCE(v_tournament.settings->'stage_1'->>'type', 'bracket');
    IF v_tournament_type = 'league' THEN
        RETURN;
    END IF;

    -- Determine winner from sets or current score
    v_sets := COALESCE(v_match.scores->'tennis'->'sets', v_match.scores->'sets', v_match.scores->'set_scores', '[]'::jsonb);
    IF jsonb_typeof(v_sets) = 'array' AND jsonb_array_length(v_sets) > 0 THEN
        FOR v_s IN SELECT * FROM jsonb_array_elements(v_sets) LOOP
            IF COALESCE((v_s->>'home')::INT, (v_s->>'team1')::INT, 0) > COALESCE((v_s->>'away')::INT, (v_s->>'team2')::INT, 0) THEN
                v_p1_sets := v_p1_sets + 1;
            ELSE
                v_p2_sets := v_p2_sets + 1;
            END IF;
        END LOOP;
    ELSE
        v_p1_sets := COALESCE((v_match.scores->'current'->>'home')::INT, 0);
        v_p2_sets := COALESCE((v_match.scores->'current'->>'away')::INT, 0);
    END IF;

    IF v_p1_sets = v_p2_sets THEN
        RETURN;
    END IF;

    v_winner_idx := CASE WHEN v_p1_sets > v_p2_sets THEN 0 ELSE 1 END;
    v_loser_idx := 1 - v_winner_idx;
    v_winner := v_match.participants->v_winner_idx;
    v_loser := v_match.participants->v_loser_idx;

    IF v_winner IS NULL THEN
        RETURN;
    END IF;

    -- CASE A: DOUBLE ELIMINATION WINNERS BRACKET
    IF v_match.bracket_type = 'main' AND v_tournament_type = 'double_elimination' THEN
        v_next_round := v_match.round_number + 1;
        v_next_order := CEIL(v_match.match_order / 2.0)::INT;
        v_slot_idx := CASE WHEN v_match.match_order % 2 = 1 THEN 0 ELSE 1 END;

        SELECT * INTO v_next_match
        FROM public.matches
        WHERE tournament_id = v_match.tournament_id
          AND bracket_type = 'main'
          AND round_number = v_next_round
          AND match_order = v_next_order
        LIMIT 1
        FOR UPDATE;

        IF FOUND THEN
            IF v_slot_idx = 0 THEN
                IF v_next_match.participants->1 IS NOT NULL THEN
                    v_updated_participants := jsonb_build_array(v_winner, v_next_match.participants->1);
                ELSE
                    v_updated_participants := jsonb_build_array(v_winner);
                END IF;
            ELSE
                IF v_next_match.participants->0 IS NOT NULL THEN
                    v_updated_participants := jsonb_build_array(v_next_match.participants->0, v_winner);
                ELSE
                    v_updated_participants := jsonb_build_array(null, v_winner);
                END IF;
            END IF;
            UPDATE public.matches SET participants = v_updated_participants WHERE id = v_next_match.id;
        ELSE
            -- Advance to Grand Final slot 0
            SELECT * INTO v_grand_final
            FROM public.matches
            WHERE tournament_id = v_match.tournament_id
              AND bracket_type = 'grand_final'
            LIMIT 1
            FOR UPDATE;
            IF FOUND THEN
                IF v_grand_final.participants->1 IS NOT NULL THEN
                    v_updated_participants := jsonb_build_array(v_winner, v_grand_final.participants->1);
                ELSE
                    v_updated_participants := jsonb_build_array(v_winner);
                END IF;
                UPDATE public.matches SET participants = v_updated_participants WHERE id = v_grand_final.id;
            END IF;
        END IF;

        -- Drop loser to Losers Bracket
        IF v_match.round_number = 1 THEN
            v_losers_round := 1;
            v_losers_order := CEIL(v_match.match_order / 2.0)::INT;
        ELSE
            v_losers_round := (v_match.round_number * 2) - 2;
            v_losers_order := v_match.match_order;
        END IF;

        SELECT * INTO v_losers_match
        FROM public.matches
        WHERE tournament_id = v_match.tournament_id
          AND bracket_type = 'losers'
          AND round_number = v_losers_round
          AND match_order = v_losers_order
        LIMIT 1
        FOR UPDATE;

        IF FOUND AND v_loser IS NOT NULL THEN
            IF v_losers_match.participants->0 IS NOT NULL AND v_losers_match.participants->0 != 'null'::jsonb THEN
                v_updated_participants := jsonb_build_array(v_losers_match.participants->0, v_loser);
            ELSE
                v_updated_participants := jsonb_build_array(v_loser);
            END IF;
            UPDATE public.matches SET participants = v_updated_participants WHERE id = v_losers_match.id;
        END IF;

    -- CASE B: DOUBLE ELIMINATION LOSERS BRACKET
    ELSIF v_match.bracket_type = 'losers' AND v_tournament_type = 'double_elimination' THEN
        v_next_round := v_match.round_number + 1;
        v_is_dropping_in := (v_match.round_number % 2 = 1);
        v_next_order := CASE WHEN v_is_dropping_in THEN v_match.match_order ELSE CEIL(v_match.match_order / 2.0)::INT END;
        v_slot_idx := CASE WHEN v_is_dropping_in THEN 1 ELSE (CASE WHEN v_match.match_order % 2 = 1 THEN 0 ELSE 1 END) END;

        SELECT * INTO v_next_match
        FROM public.matches
        WHERE tournament_id = v_match.tournament_id
          AND bracket_type = 'losers'
          AND round_number = v_next_round
          AND match_order = v_next_order
        LIMIT 1
        FOR UPDATE;

        IF FOUND THEN
            IF v_slot_idx = 0 THEN
                IF v_next_match.participants->1 IS NOT NULL THEN
                    v_updated_participants := jsonb_build_array(v_winner, v_next_match.participants->1);
                ELSE
                    v_updated_participants := jsonb_build_array(v_winner);
                END IF;
            ELSE
                IF v_next_match.participants->0 IS NOT NULL THEN
                    v_updated_participants := jsonb_build_array(v_next_match.participants->0, v_winner);
                ELSE
                    v_updated_participants := jsonb_build_array(null, v_winner);
                END IF;
            END IF;
            UPDATE public.matches SET participants = v_updated_participants WHERE id = v_next_match.id;
        ELSE
            -- Advance to Grand Final slot 1
            SELECT * INTO v_grand_final
            FROM public.matches
            WHERE tournament_id = v_match.tournament_id
              AND bracket_type = 'grand_final'
            LIMIT 1
            FOR UPDATE;
            IF FOUND THEN
                IF v_grand_final.participants->0 IS NOT NULL THEN
                    v_updated_participants := jsonb_build_array(v_grand_final.participants->0, v_winner);
                ELSE
                    v_updated_participants := jsonb_build_array(null, v_winner);
                END IF;
                UPDATE public.matches SET participants = v_updated_participants WHERE id = v_grand_final.id;
            END IF;
        END IF;

    -- CASE C: GRAND FINAL OR SINGLE ELIMINATION
    ELSIF v_match.bracket_type = 'grand_final' THEN
        UPDATE public.tournaments SET status = 'completed' WHERE id = v_match.tournament_id;
    ELSE
        v_next_round := v_match.round_number + 1;
        v_next_order := CEIL(v_match.match_order / 2.0)::INT;
        v_slot_idx := CASE WHEN v_match.match_order % 2 = 1 THEN 0 ELSE 1 END;

        SELECT * INTO v_next_match
        FROM public.matches
        WHERE tournament_id = v_match.tournament_id
          AND bracket_type = v_match.bracket_type
          AND round_number = v_next_round
          AND match_order = v_next_order
        LIMIT 1
        FOR UPDATE;

        IF FOUND THEN
            IF v_slot_idx = 0 THEN
                IF v_next_match.participants->1 IS NOT NULL THEN
                    v_updated_participants := jsonb_build_array(v_winner, v_next_match.participants->1);
                ELSE
                    v_updated_participants := jsonb_build_array(v_winner);
                END IF;
            ELSE
                IF v_next_match.participants->0 IS NOT NULL THEN
                    v_updated_participants := jsonb_build_array(v_next_match.participants->0, v_winner);
                ELSE
                    v_updated_participants := jsonb_build_array(null, v_winner);
                END IF;
            END IF;
            UPDATE public.matches SET participants = v_updated_participants WHERE id = v_next_match.id;
        ELSE
            -- No next match exists -> This was the Championship Final!
            UPDATE public.tournaments SET status = 'completed' WHERE id = v_match.tournament_id;
        END IF;
    END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.advance_tournament_match(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.advance_tournament_match(UUID) TO service_role;


-- 2. [P1] Lock match_events INSERT & update_match_score() when match is completed
DROP POLICY IF EXISTS "Only match organizers and accepted umpires can insert events" ON public.match_events;
CREATE POLICY "Only match organizers and accepted umpires can insert events"
ON public.match_events FOR INSERT
WITH CHECK (
  EXISTS (
    SELECT 1 FROM public.matches
    WHERE id = match_id
      AND status != 'completed'
      AND (
        organizer_id = (SELECT auth.uid())
        OR (umpire_id = (SELECT auth.uid()) AND umpire_invite_status = 'accepted')
      )
  )
);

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
    SELECT * INTO v_match FROM public.matches WHERE id = NEW.match_id FOR UPDATE;
    IF NOT FOUND OR v_match.status = 'completed' THEN
        RETURN NEW;
    END IF;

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
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';


-- 3. [P1] Exclude soft-deleted users from search_umpires RPC
CREATE OR REPLACE FUNCTION public.search_umpires(p_query TEXT)
RETURNS TABLE (
  id UUID,
  username TEXT
) AS $$
DECLARE
  v_escaped TEXT;
BEGIN
  IF length(trim(coalesce(p_query, ''))) < 3 THEN
    RETURN;
  END IF;

  v_escaped := replace(replace(replace(trim(p_query), '\', '\\'), '%', '\%'), '_', '\_');

  RETURN QUERY
  SELECT u.id, u.username
  FROM public.users u
  WHERE u.deleted_at IS NULL
    AND (
      u.username ILIKE '%' || v_escaped || '%'
      OR u.email ILIKE v_escaped || '%'
    )
  LIMIT 10;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.search_umpires(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_umpires(TEXT) TO authenticated;


-- 4. [P1] Restrict direct INSERT on tournament_participants to tournament organizers
--    Public signups go through the tournament-signup Edge Function (service_role + Turnstile + rate limits).
DROP POLICY IF EXISTS "Allow public signups" ON public.tournament_participants;
DROP POLICY IF EXISTS "Organizers can add tournament participants" ON public.tournament_participants;
CREATE POLICY "Organizers can add tournament participants"
ON public.tournament_participants FOR INSERT
WITH CHECK (
    EXISTS (
        SELECT 1 FROM public.tournaments t
        WHERE t.id = tournament_id
          AND t.organizer_id = (SELECT auth.uid())
    )
);
