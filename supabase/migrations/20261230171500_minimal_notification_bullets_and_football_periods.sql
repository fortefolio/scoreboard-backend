-- Option B: Minimal bullet-list formatting for stacked push notifications
-- (eliminates vertical emoji overlap on iOS/iPadOS lock screens)
-- Also enables Football/Futsal period-change notifications (Half-time, 2nd Half, Extra Time, Penalties).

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
    v_period_label TEXT;
BEGIN
    IF v_lang NOT IN ('en', 'pt', 'es') THEN
        v_lang := 'en';
    END IF;

    IF p_event_kind = 'match_completed' THEN
        RETURN '• Final' || CASE WHEN COALESCE(p_score_summary, '') <> '' THEN ': ' || p_score_summary ELSE '' END;
    END IF;

    IF p_event_kind = 'match_started' THEN
        RETURN '• ' || CASE v_lang
            WHEN 'pt' THEN 'Jogo iniciado'
            WHEN 'es' THEN 'Partido iniciado'
            ELSE 'Match started'
        END;
    END IF;

    IF p_event_kind = 'period' THEN
        v_period_label := CASE
            WHEN p_period IN ('Intervalo', 'Half Time', 'Half-time', 'HT') THEN
                CASE v_lang WHEN 'pt' THEN 'Intervalo' WHEN 'es' THEN 'Descanso' ELSE 'Half-time' END
            WHEN p_period IN ('2ª Parte', '2nd Half') THEN
                CASE v_lang WHEN 'pt' THEN '2ª Parte iniciada' WHEN 'es' THEN '2ª Parte iniciada' ELSE '2nd Half started' END
            WHEN p_period IN ('Prolongamento', 'Extra Time') THEN
                CASE v_lang WHEN 'pt' THEN 'Prolongamento' WHEN 'es' THEN 'Prórroga' ELSE 'Extra Time' END
            WHEN p_period IN ('Penáltis', 'Penalties') THEN
                CASE v_lang WHEN 'pt' THEN 'Penáltis' WHEN 'es' THEN 'Penaltis' ELSE 'Penalties' END
            ELSE
                COALESCE(p_period, CASE v_lang WHEN 'pt' THEN 'Período' WHEN 'es' THEN 'Periodo' ELSE 'Period' END)
        END;
        RETURN '• ' || v_period_label
            || CASE WHEN COALESCE(p_score_summary, '') <> '' THEN ' (' || p_score_summary || ')' ELSE '' END;
    END IF;

    IF p_event_kind = 'red_card' THEN
        RETURN '• ' || CASE v_lang
            WHEN 'pt' THEN 'Cartão Vermelho'
            WHEN 'es' THEN 'Tarjeta Roja'
            ELSE 'Red Card'
        END || COALESCE(' · ' || v_scoring_team, '');
    END IF;

    IF p_event_kind = 'yellow_card' THEN
        RETURN '• ' || CASE v_lang
            WHEN 'pt' THEN 'Cartão Amarelo'
            WHEN 'es' THEN 'Tarjeta Amarilla'
            ELSE 'Yellow Card'
        END || COALESCE(' · ' || v_scoring_team, '');
    END IF;

    IF p_event_kind = 'goal' THEN
        IF v_scoring_team IS NOT NULL AND p_new_s1 IS NOT NULL AND p_new_s2 IS NOT NULL THEN
            RETURN '• ' || CASE v_lang
                WHEN 'pt' THEN 'Golo · '
                WHEN 'es' THEN 'Gol · '
                ELSE 'Goal · '
            END || v_scoring_team || ' (' || p_new_s1 || '–' || p_new_s2 || ')';
        ELSE
            RETURN '• ' || COALESCE(p_new_s1 || '–' || p_new_s2, 'Goal');
        END IF;
    END IF;

    IF p_sport_slug = 'basketball' AND p_new_s1 IS NOT NULL AND p_new_s2 IS NOT NULL THEN
        RETURN '• ' || CASE
            WHEN v_scoring_team IS NOT NULL THEN v_scoring_team || COALESCE(' (+' || p_delta || ')', '') || ' · '
            ELSE ''
        END || COALESCE(p_period || ' · ', '') || p_new_s1 || '–' || p_new_s2;
    END IF;

    IF p_last_set_num IS NOT NULL THEN
        RETURN '• Set ' || p_last_set_num || ': ' || COALESCE(p_last_set_s1, '0') || '–' || COALESCE(p_last_set_s2, '0');
    END IF;

    IF p_new_s1 IS NOT NULL AND p_new_s2 IS NOT NULL THEN
        IF COALESCE(p_set_str, '') <> '' THEN
            RETURN '• ' || CASE v_lang
                WHEN 'pt' THEN 'Ao vivo: '
                WHEN 'es' THEN 'En vivo: '
                ELSE 'Live: '
            END || p_set_str || ' (' || p_new_s1 || '–' || p_new_s2 || ')';
        ELSIF v_scoring_team IS NOT NULL THEN
            RETURN '• ' || v_scoring_team || CASE v_lang
                WHEN 'pt' THEN ' marcou · '
                WHEN 'es' THEN ' anotó · '
                ELSE ' scored · '
            END || p_new_s1 || '–' || p_new_s2;
        ELSE
            RETURN '• ' || CASE v_lang
                WHEN 'pt' THEN 'Resultado: '
                WHEN 'es' THEN 'Marcador: '
                ELSE 'Score: '
            END || p_new_s1 || '–' || p_new_s2;
        END IF;
    END IF;

    RETURN '• ' || COALESCE(NULLIF(p_score_summary, ''), CASE v_lang
        WHEN 'pt' THEN 'Jogo atualizado'
        WHEN 'es' THEN 'Partido actualizado'
        ELSE 'Match updated'
    END);
END;
$$;

-- Extend handle_match_score_update_notification to also emit period-change notifications for Football/Futsal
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

    -- Detect Football/Futsal period changes alongside Basketball quarter changes
    IF position('v_sport_slug = ''basketball'' AND TG_OP = ''UPDATE'' THEN' IN v_def) > 0
       AND position('NEW.scores->''football''->>''period''' IN v_def) = 0 THEN
        v_def := replace(
            v_def,
            'IF v_sport_slug = ''basketball'' AND TG_OP = ''UPDATE'' THEN
        v_quarter_changed := (
            (NEW.scores->''basketball''->>''period'') IS DISTINCT FROM (OLD.scores->''basketball''->>''period'')
        );
    END IF;',
            'IF v_sport_slug = ''basketball'' AND TG_OP = ''UPDATE'' THEN
        v_quarter_changed := (
            (NEW.scores->''basketball''->>''period'') IS DISTINCT FROM (OLD.scores->''basketball''->>''period'')
        );
    ELSIF v_sport_slug IN (''football'', ''futsal'') AND TG_OP = ''UPDATE'' THEN
        v_quarter_changed := (
            (NEW.scores->''football''->>''period'') IS DISTINCT FROM (OLD.scores->''football''->>''period'')
            AND (OLD.scores->''football''->>''period'') IS NOT NULL
            AND (NEW.scores->''football''->>''period'') IS NOT NULL
        );
    END IF;'
        );
    END IF;

    -- Populate v_period for football/futsal as well as basketball
    IF position('v_period := NEW.scores->''basketball''->>''period'';' IN v_def) > 0 THEN
        v_def := replace(
            v_def,
            'v_period := NEW.scores->''basketball''->>''period'';',
            'v_period := COALESCE(NEW.scores->''basketball''->>''period'', NEW.scores->''football''->>''period'');'
        );
    END IF;

    -- Emit period event kind for football/futsal period transitions
    IF position('ELSIF v_sport_slug = ''basketball'' AND v_quarter_changed AND NOT v_games_or_points_changed THEN' IN v_def) > 0 THEN
        v_def := replace(
            v_def,
            'ELSIF v_sport_slug = ''basketball'' AND v_quarter_changed AND NOT v_games_or_points_changed THEN',
            'ELSIF v_sport_slug IN (''basketball'', ''football'', ''futsal'') AND v_quarter_changed AND NOT v_games_or_points_changed THEN'
        );
    END IF;

    -- Allow football/futsal period changes past per-sport filter
    IF position('v_should_notify := (v_games_or_points_changed AND v_fb_goals) OR (v_cards_changed AND v_fb_cards);' IN v_def) > 0 THEN
        v_def := replace(
            v_def,
            'v_should_notify := (v_games_or_points_changed AND v_fb_goals) OR (v_cards_changed AND v_fb_cards);',
            'v_should_notify := (v_games_or_points_changed AND v_fb_goals) OR (v_cards_changed AND v_fb_cards) OR v_quarter_changed;'
        );
    END IF;

    -- Treat Football/Futsal score decrements (-1 corrections) as non-milestone live updates
    -- so they don't stick in history as a stale "Score: X–Y" line.
    IF position('OR (v_sport_slug IN (''football'', ''futsal'') AND (v_games_or_points_changed OR v_cards_changed))' IN v_def) > 0 THEN
        v_def := replace(
            v_def,
            'OR (v_sport_slug IN (''football'', ''futsal'') AND (v_games_or_points_changed OR v_cards_changed))',
            'OR (v_sport_slug IN (''football'', ''futsal'') AND (v_event_kind = ''goal'' OR v_cards_changed))'
        );
    END IF;

    -- When a Football/Futsal goal is undone (-1), replace the previous goal line instead of stacking a duplicate.
    IF position('IF v_prev_is_live AND jsonb_array_length(v_prev_history) > 0 THEN' IN v_def) > 0 THEN
        v_def := replace(
            v_def,
            'IF v_prev_is_live AND jsonb_array_length(v_prev_history) > 0 THEN',
            'IF (
            v_prev_is_live
            OR (
                v_sport_slug IN (''football'', ''futsal'')
                AND v_event_kind = ''score_update''
                AND (v_new_s1 < v_eff_old_s1 OR v_new_s2 < v_eff_old_s2)
                AND COALESCE(v_existing_data->>''event_kind'', '''') = ''goal''
            )
        ) AND jsonb_array_length(v_prev_history) > 0 THEN'
        );
    END IF;

    EXECUTE v_def;
END;
$$;
