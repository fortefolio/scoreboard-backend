-- Localize match push notifications per follower using users.preferences->>'language'
-- Supports English ('en', default), Portuguese ('pt'), and Spanish ('es').

CREATE OR REPLACE FUNCTION public.format_match_notification_line(
    p_lang TEXT,
    p_event_kind TEXT,
    p_sport_icon TEXT,
    p_sport_slug TEXT,
    p_updated_side TEXT,
    p_delta INT,
    p_team1_name TEXT,
    p_team2_name TEXT,
    p_new_s1 INT,
    p_new_s2 INT,
    p_period TEXT,
    p_set_str TEXT,
    p_score_summary TEXT,
    p_last_set_num INT,
    p_last_set_s1 TEXT,
    p_last_set_s2 TEXT
)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_lang TEXT := LOWER(COALESCE(p_lang, 'en'));
    v_scoring_team TEXT := CASE
        WHEN p_updated_side = 'home' THEN p_team1_name
        WHEN p_updated_side = 'away' THEN p_team2_name
        ELSE NULL
    END;
BEGIN
    IF v_lang NOT IN ('en', 'pt', 'es') THEN
        v_lang := 'en';
    END IF;

    IF p_event_kind = 'match_completed' THEN
        RETURN CASE v_lang
            WHEN 'pt' THEN 'Final'
            WHEN 'es' THEN 'Final'
            ELSE 'Final'
        END || CASE WHEN COALESCE(p_score_summary, '') <> '' THEN ': ' || p_score_summary ELSE '' END;
    END IF;

    IF p_event_kind = 'match_started' THEN
        RETURN CASE v_lang
            WHEN 'pt' THEN 'Jogo iniciado'
            WHEN 'es' THEN 'Partido iniciado'
            ELSE 'Match started'
        END;
    END IF;

    IF p_event_kind = 'period' THEN
        RETURN p_sport_icon || COALESCE(p_period, CASE v_lang WHEN 'pt' THEN 'Período' WHEN 'es' THEN 'Periodo' ELSE 'Period' END)
            || CASE WHEN COALESCE(p_score_summary, '') <> '' THEN ' · ' || p_score_summary ELSE '' END;
    END IF;

    IF p_event_kind = 'red_card' THEN
        RETURN '🟥 ' || CASE v_lang
            WHEN 'pt' THEN 'Cartão Vermelho'
            WHEN 'es' THEN 'Tarjeta Roja'
            ELSE 'Red Card'
        END || COALESCE(' · ' || v_scoring_team, '');
    END IF;

    IF p_event_kind = 'yellow_card' THEN
        RETURN '🟨 ' || CASE v_lang
            WHEN 'pt' THEN 'Cartão Amarelo'
            WHEN 'es' THEN 'Tarjeta Amarilla'
            ELSE 'Yellow Card'
        END || COALESCE(' · ' || v_scoring_team, '');
    END IF;

    IF p_event_kind = 'goal' THEN
        IF p_updated_side = 'home' THEN
            RETURN '⚽ ' || CASE v_lang
                WHEN 'pt' THEN 'Golo! ['
                WHEN 'es' THEN '¡Gol! ['
                ELSE 'Goal! ['
            END || p_new_s1 || '] - ' || p_new_s2 || ' ' || p_team1_name;
        ELSIF p_updated_side = 'away' THEN
            RETURN '⚽ ' || CASE v_lang
                WHEN 'pt' THEN 'Golo! '
                WHEN 'es' THEN '¡Gol! '
                ELSE 'Goal! '
            END || p_new_s1 || ' - [' || p_new_s2 || '] ' || p_team2_name;
        ELSE
            RETURN '⚽ ' || p_new_s1 || ' - ' || p_new_s2;
        END IF;
    END IF;

    IF p_sport_slug = 'basketball' AND p_new_s1 IS NOT NULL AND p_new_s2 IS NOT NULL THEN
        RETURN '🏀 ' || CASE
            WHEN v_scoring_team IS NOT NULL THEN v_scoring_team || COALESCE(' (+' || p_delta || ')', '') || ' · '
            ELSE ''
        END || COALESCE(p_period || ' · ', '') || p_new_s1 || ' - ' || p_new_s2;
    END IF;

    IF p_last_set_num IS NOT NULL THEN
        RETURN p_sport_icon || 'Set ' || p_last_set_num || ': ' || COALESCE(p_last_set_s1, '0') || ' - ' || COALESCE(p_last_set_s2, '0');
    END IF;

    IF p_new_s1 IS NOT NULL AND p_new_s2 IS NOT NULL THEN
        IF COALESCE(p_set_str, '') <> '' THEN
            RETURN p_sport_icon || CASE v_lang
                WHEN 'pt' THEN 'Ao vivo: '
                WHEN 'es' THEN 'En vivo: '
                ELSE 'Live: '
            END || p_set_str || ' (' || p_new_s1 || '-' || p_new_s2 || ')';
        ELSIF v_scoring_team IS NOT NULL THEN
            RETURN v_scoring_team || CASE v_lang
                WHEN 'pt' THEN ' marcou · '
                WHEN 'es' THEN ' anotó · '
                ELSE ' scored · '
            END || p_new_s1 || ' - ' || p_new_s2;
        ELSE
            RETURN CASE v_lang
                WHEN 'pt' THEN 'Resultado: '
                WHEN 'es' THEN 'Marcador: '
                ELSE 'Score: '
            END || p_new_s1 || ' - ' || p_new_s2;
        END IF;
    END IF;

    RETURN COALESCE(NULLIF(p_score_summary, ''), CASE v_lang
        WHEN 'pt' THEN 'Jogo atualizado'
        WHEN 'es' THEN 'Partido actualizado'
        ELSE 'Match updated'
    END);
END;
$$;

DO $$
DECLARE
    v_def TEXT;
BEGIN
    SELECT pg_get_functiondef(p.oid)
    INTO v_def
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'handle_match_score_update_notification'
    LIMIT 1;

    IF v_def IS NULL THEN
        RAISE EXCEPTION 'handle_match_score_update_notification not found';
    END IF;

    -- Include user preferred language in the follower cursor query
    IF position('u.preferences->''notifications'' AS notif_prefs' IN v_def) > 0
       AND position('AS user_lang' IN v_def) = 0 THEN
        v_def := replace(
            v_def,
            'SELECT DISTINCT f.user_id, u.preferences->''notifications'' AS notif_prefs',
            'SELECT DISTINCT f.user_id, u.preferences->''notifications'' AS notif_prefs, COALESCE(u.preferences->>''language'', ''en'') AS user_lang'
        );
    END IF;

    -- Recompute localized v_event_line per follower before appending to history
    IF position('v_history' IN v_def) > 0
       AND position('format_match_notification_line(' IN v_def) = 0 THEN
        v_def := replace(
            v_def,
            'jsonb_build_array(v_event_line) || v_prev_history',
            'jsonb_build_array(public.format_match_notification_line(r_follower.user_lang, v_event_kind, v_sport_icon, v_sport_slug, v_updated_side, v_delta, v_team1_name, v_team2_name, v_new_s1, v_new_s2, v_period, v_set_str, v_score_summary, CASE WHEN v_sets_changed AND v_sets IS NOT NULL THEN jsonb_array_length(v_sets) ELSE NULL END, v_s1, v_s2)) || v_prev_history'
        );
    END IF;

    EXECUTE v_def;
END $$;
