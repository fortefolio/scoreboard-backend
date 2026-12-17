-- ============================================================================
-- Migration: 20261217160500_sport_specific_rally_rules.sql
-- Purpose:
--   Upgrade `public.calculate_volleyball_score` to match client engines for all
--   rally_sets sports:
--     - Pickleball: side-out scoring (unless scoring_mode = 'rally') + doubles Server 1/2
--     - Table Tennis: 2-serve rotation (1-serve at deuce) + 5-pt deciding set switch
--     - Badminton: 21-pt sets, 30-pt cap, 11-pt deciding set switch
--     - Beach Volleyball & Indoor Volleyball: preserved
-- ============================================================================

CREATE OR REPLACE FUNCTION public.calculate_volleyball_score(
    p_scores JSONB,
    v_side TEXT,
    v_rules JSONB
)
RETURNS JSONB AS $$
DECLARE
    v_sport_lower TEXT := regexp_replace(lower(COALESCE(v_rules->>'sport_type', 'volleyball')), '\s+', '_', 'g');
    v_is_beach BOOLEAN := (v_sport_lower = 'beach_volleyball');
    v_is_badminton BOOLEAN := (v_sport_lower = 'badminton');
    v_is_table_tennis BOOLEAN := (v_sport_lower = 'table_tennis');
    v_is_pickleball BOOLEAN := (v_sport_lower = 'pickleball');
    v_is_doubles BOOLEAN := COALESCE((v_rules->>'is_doubles')::BOOLEAN, FALSE);
    v_is_side_out BOOLEAN := (v_is_pickleball AND COALESCE(v_rules->>'scoring_mode', 'side_out') != 'rally');

    v_max_sets INT := COALESCE(
        (v_rules->>'max_sets')::INT,
        CASE
            WHEN (v_rules->>'match_format') = 'best_of_5' THEN 5
            WHEN (v_rules->>'match_format') = 'best_of_1' THEN 1
            WHEN v_is_table_tennis THEN 5
            ELSE 3
        END
    );
    v_sets_to_win INT;
    v_sets JSONB := COALESCE(p_scores->'sets', p_scores->'set_scores', '[]'::jsonb);
    v_current_set INT := COALESCE((p_scores->>'current_set')::INT, jsonb_array_length(v_sets) + 1);
    v_is_deciding_set BOOLEAN;
    v_default_regular INT;
    v_default_deciding INT;
    v_target_points INT;
    v_point_cap INT;
    v_p1_current INT := COALESCE((p_scores->'current'->>'home')::INT, 0);
    v_p2_current INT := COALESCE((p_scores->'current'->>'away')::INT, 0);
    v_prev_server INT := COALESCE((p_scores->>'serving_index')::INT, 0);
    v_prev_server_num INT := COALESCE((p_scores->>'server_number')::INT, CASE WHEN v_is_doubles THEN 2 ELSE 1 END);
    v_initial_set_server INT := COALESCE((p_scores->'volleyball'->>'initial_set_server')::INT, v_prev_server);
    v_winner_idx INT := CASE WHEN v_side = 'home' THEN 0 ELSE 1 END;
    v_is_sideout BOOLEAN;
    v_serving_idx INT;
    v_server_num INT := NULL;
    v_in_deuce BOOLEAN;
    v_flips INT;
    v_set_won BOOLEAN := FALSE;
    v_match_won BOOLEAN := FALSE;
    v_sets_p1 INT := 0;
    v_sets_p2 INT := 0;
    v_total_pts INT;
    v_change_ends BOOLEAN := FALSE;
    v_tech_timeout BOOLEAN := FALSE;
    v_current_set_rallies JSONB := COALESCE(p_scores->'volleyball'->'current_set_rallies', '[]'::jsonb);
    v_current_set_points JSONB := COALESCE(p_scores->'volleyball'->'current_set_points', '[]'::jsonb);
    v_s JSONB;
    v_next_volleyball JSONB;
    v_result JSONB;
BEGIN
    IF COALESCE((p_scores->>'match_won')::BOOLEAN, FALSE) THEN
        RETURN p_scores;
    END IF;

    v_sets_to_win := CEIL(v_max_sets::NUMERIC / 2.0)::INT;
    v_is_deciding_set := (v_max_sets > 1 AND jsonb_array_length(v_sets) = (v_max_sets - 1));

    v_default_regular := CASE
        WHEN v_is_beach OR v_is_badminton THEN 21
        WHEN v_is_table_tennis OR v_is_pickleball THEN 11
        ELSE 25
    END;
    v_default_deciding := CASE
        WHEN v_is_badminton THEN 21
        WHEN v_is_table_tennis OR v_is_pickleball THEN 11
        ELSE 15
    END;

    v_target_points := CASE
        WHEN v_is_deciding_set THEN COALESCE((v_rules->>'deciding_set_points')::INT, v_default_deciding)
        ELSE COALESCE((v_rules->>'points_per_set')::INT, v_default_regular)
    END;

    v_point_cap := CASE
        WHEN v_is_deciding_set AND (v_rules ? 'deciding_set_cap') AND v_rules->>'deciding_set_cap' IS NOT NULL
            THEN (v_rules->>'deciding_set_cap')::INT
        WHEN (v_rules ? 'point_cap') AND v_rules->>'point_cap' IS NOT NULL
            THEN (v_rules->>'point_cap')::INT
        WHEN v_is_badminton THEN 30
        ELSE NULL
    END;

    v_is_sideout := (v_winner_idx != v_prev_server);
    v_serving_idx := v_winner_idx;
    IF v_is_pickleball AND v_is_doubles THEN
        v_server_num := v_prev_server_num;
    END IF;

    IF v_is_side_out THEN
        IF v_winner_idx = v_prev_server THEN
            IF v_side = 'home' THEN v_p1_current := v_p1_current + 1; ELSE v_p2_current := v_p2_current + 1; END IF;
            v_serving_idx := v_prev_server;
        ELSIF v_is_doubles AND v_prev_server_num = 1 THEN
            v_serving_idx := v_prev_server;
            v_server_num := 2;
            v_is_sideout := FALSE;
        ELSE
            v_serving_idx := v_winner_idx;
            IF v_is_doubles THEN v_server_num := 1; END IF;
        END IF;
    ELSE
        IF v_side = 'home' THEN v_p1_current := v_p1_current + 1; ELSE v_p2_current := v_p2_current + 1; END IF;
    END IF;

    v_total_pts := v_p1_current + v_p2_current;

    IF v_is_table_tennis THEN
        v_in_deuce := (v_p1_current >= v_target_points - 1 AND v_p2_current >= v_target_points - 1);
        v_flips := CASE WHEN v_in_deuce THEN v_total_pts ELSE (v_total_pts / 2) END;
        v_serving_idx := CASE WHEN (v_flips % 2 = 0) THEN v_initial_set_server ELSE (1 - v_initial_set_server) END;
    END IF;

    v_current_set_points := v_current_set_points || to_jsonb(v_p1_current::TEXT || '-' || v_p2_current::TEXT);
    v_current_set_rallies := v_current_set_rallies || jsonb_build_array(
        jsonb_build_object(
            'rally_number', jsonb_array_length(v_current_set_rallies) + 1,
            'server', v_prev_server,
            'winner', v_winner_idx,
            'is_sideout', v_is_sideout,
            'is_break_point', NOT v_is_sideout,
            'score_after', jsonb_build_object('home', v_p1_current, 'away', v_p2_current)
        )
    );

    IF v_point_cap IS NOT NULL AND (v_p1_current >= v_point_cap OR v_p2_current >= v_point_cap) THEN
        v_set_won := TRUE;
    ELSIF (v_p1_current >= v_target_points OR v_p2_current >= v_target_points) AND ABS(v_p1_current - v_p2_current) >= 2 THEN
        v_set_won := TRUE;
    END IF;

    IF v_is_beach THEN
        IF v_set_won THEN v_change_ends := TRUE;
        ELSIF v_is_deciding_set AND v_total_pts > 0 AND (v_total_pts % 5 = 0) THEN v_change_ends := TRUE;
        ELSIF (NOT v_is_deciding_set) AND v_total_pts > 0 AND (v_total_pts % 7 = 0) THEN v_change_ends := TRUE;
        END IF;
        IF (NOT v_is_deciding_set) AND (NOT v_set_won) AND v_total_pts = 21 THEN v_tech_timeout := TRUE; END IF;
    ELSIF v_is_badminton THEN
        IF v_set_won THEN v_change_ends := TRUE;
        ELSIF v_is_deciding_set AND GREATEST(v_p1_current, v_p2_current) = 11 AND LEAST(v_p1_current, v_p2_current) < 11 THEN v_change_ends := TRUE;
        END IF;
    ELSIF v_is_table_tennis THEN
        IF v_set_won THEN v_change_ends := TRUE;
        ELSIF v_is_deciding_set AND GREATEST(v_p1_current, v_p2_current) = 5 AND LEAST(v_p1_current, v_p2_current) < 5 THEN v_change_ends := TRUE;
        END IF;
    ELSIF NOT v_is_pickleball THEN
        IF v_set_won THEN v_change_ends := TRUE;
        ELSIF v_is_deciding_set AND GREATEST(v_p1_current, v_p2_current) = 8 AND LEAST(v_p1_current, v_p2_current) < 8 THEN v_change_ends := TRUE;
        END IF;
    ELSIF v_set_won THEN
        v_change_ends := TRUE;
    END IF;

    IF v_set_won THEN
        v_sets := v_sets || jsonb_build_array(
            jsonb_build_object(
                'team1', v_p1_current,
                'team2', v_p2_current,
                'home', v_p1_current,
                'away', v_p2_current,
                'rallies_history', v_current_set_rallies,
                'points_progression', v_current_set_points
            )
        );
        FOR v_s IN SELECT * FROM jsonb_array_elements(v_sets) LOOP
            IF COALESCE((v_s->>'home')::INT, (v_s->>'team1')::INT, 0) > COALESCE((v_s->>'away')::INT, (v_s->>'team2')::INT, 0) THEN
                v_sets_p1 := v_sets_p1 + 1;
            ELSE
                v_sets_p2 := v_sets_p2 + 1;
            END IF;
        END LOOP;
        v_match_won := (v_sets_p1 >= v_sets_to_win OR v_sets_p2 >= v_sets_to_win);
        v_next_volleyball := jsonb_build_object(
            'current_set_rallies', '[]'::jsonb,
            'current_set_points', '[]'::jsonb,
            'last_rally_sideout', v_is_sideout,
            'change_ends', v_change_ends,
            'technical_timeout', FALSE,
            'is_deciding_set', (NOT v_match_won AND v_max_sets > 1 AND jsonb_array_length(v_sets) = (v_max_sets - 1)),
            'initial_set_server', CASE WHEN v_is_table_tennis THEN (1 - v_initial_set_server) ELSE v_serving_idx END
        );
        v_result := jsonb_build_object(
            'current', jsonb_build_object('home', 0, 'away', 0),
            'sets', v_sets,
            'set_scores', v_sets,
            'final_sets', jsonb_build_array(v_sets_p1, v_sets_p2),
            'current_set', CASE WHEN v_match_won THEN v_current_set ELSE v_current_set + 1 END,
            'serving_index', CASE WHEN v_is_table_tennis THEN (1 - v_initial_set_server) ELSE v_serving_idx END,
            'match_won', v_match_won,
            'volleyball', v_next_volleyball
        );
    ELSE
        FOR v_s IN SELECT * FROM jsonb_array_elements(v_sets) LOOP
            IF COALESCE((v_s->>'home')::INT, (v_s->>'team1')::INT, 0) > COALESCE((v_s->>'away')::INT, (v_s->>'team2')::INT, 0) THEN
                v_sets_p1 := v_sets_p1 + 1;
            ELSE
                v_sets_p2 := v_sets_p2 + 1;
            END IF;
        END LOOP;
        v_next_volleyball := jsonb_build_object(
            'current_set_rallies', v_current_set_rallies,
            'current_set_points', v_current_set_points,
            'last_rally_sideout', v_is_sideout,
            'change_ends', v_change_ends,
            'technical_timeout', v_tech_timeout,
            'is_deciding_set', v_is_deciding_set,
            'initial_set_server', v_initial_set_server
        );
        v_result := jsonb_build_object(
            'current', jsonb_build_object('home', v_p1_current, 'away', v_p2_current),
            'sets', v_sets,
            'set_scores', v_sets,
            'final_sets', jsonb_build_array(v_sets_p1, v_sets_p2),
            'current_set', v_current_set,
            'serving_index', v_serving_idx,
            'match_won', FALSE,
            'volleyball', v_next_volleyball
        );
    END IF;

    IF v_server_num IS NOT NULL THEN
        v_result := v_result || jsonb_build_object('server_number', v_server_num);
    END IF;

    RETURN v_result;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';
