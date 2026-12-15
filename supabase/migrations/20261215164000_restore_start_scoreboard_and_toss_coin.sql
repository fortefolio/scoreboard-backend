-- Restore start_scoreboard and toss_coin meta-event handlers in update_match_score()
-- (accidentally omitted when 20261210100000_padel_americano_mexicano.sql replaced the function).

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
    v_points_per_match INT;
    v_total_points INT;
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
    v_scores := COALESCE(v_match.scores, '{"current": {"home": 0, "away": 0}, "serving_index": 0}'::jsonb);
    v_event_type := NEW.event_data->>'type';

    -- Handle Meta-Events
    IF v_event_type = 'start_scoreboard' THEN
        IF NEW.event_data ? 'initial_server_index' THEN
            v_scores := jsonb_set(v_scores, '{serving_index}', (NEW.event_data->'initial_server_index'));
        END IF;
        UPDATE public.matches SET status = 'ongoing', scores = v_scores, updated_at = NOW() WHERE id = NEW.match_id;
        RETURN NEW;
    END IF;

    IF v_event_type = 'toss_coin' THEN
        v_scores := jsonb_set(v_scores, '{serving_index}', (NEW.event_data->'winner_index'));
        UPDATE public.matches SET scores = v_scores, updated_at = NOW() WHERE id = NEW.match_id;
        RETURN NEW;
    END IF;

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
                IF COALESCE(v_rules->>'scoring_mode', '') = 'americano' THEN
                    IF NOT (v_scores ? 'current') THEN
                        v_scores := jsonb_set(v_scores, '{current}', '{"home": 0, "away": 0}'::jsonb);
                    END IF;
                    v_scores := jsonb_set(
                        v_scores,
                        ARRAY['current', v_side],
                        to_jsonb(COALESCE((v_scores->'current'->>v_side)::INT, 0) + 1)
                    );
                    v_points_per_match := GREATEST(COALESCE((v_rules->>'points_per_match')::INT, 24), 1);
                    v_total_points := COALESCE((v_scores->'current'->>'home')::INT, 0) + COALESCE((v_scores->'current'->>'away')::INT, 0);
                    IF v_total_points >= v_points_per_match THEN
                        v_match_won := TRUE;
                    END IF;
                ELSE
                    IF NOT (v_scores ? 'tennis') THEN
                        v_scores := jsonb_set(v_scores, '{tennis}', '{"points": [0,0], "games": [0,0], "sets": [], "current_set": 1, "is_tiebreak": false}'::jsonb);
                    END IF;
                    IF v_sport_key = 'padel' AND NOT (v_rules ? 'no_ad') THEN
                        v_rules := jsonb_set(v_rules, '{no_ad}', 'true'::jsonb);
                    END IF;
                    v_result := public.calculate_tennis_score(v_scores, (CASE WHEN v_side = 'home' THEN 0 ELSE 1 END), v_rules);
                    v_match_won := COALESCE((v_result->>'match_won')::BOOLEAN, FALSE);
                    v_scores := v_scores || v_result;
                END IF;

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
                IF NOT (v_scores ? 'current') THEN
                    v_scores := jsonb_set(v_scores, '{current}', '{"home": 0, "away": 0}'::jsonb);
                END IF;
                v_scores := jsonb_set(v_scores, ARRAY['current', v_side],
                    ((COALESCE((v_scores->'current'->>v_side)::INT, 0) + COALESCE((NEW.event_data->>'points')::INT, 1))::TEXT)::jsonb);

            ELSE
                IF NOT (v_scores ? 'current') THEN
                    v_scores := jsonb_set(v_scores, '{current}', '{"home": 0, "away": 0}'::jsonb);
                END IF;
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
