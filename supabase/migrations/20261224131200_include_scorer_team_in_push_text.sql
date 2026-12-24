-- Include the scoring team name in Ultimate Frisbee, Basketball, and generic
-- match notification lines so push banners always show who scored.

DO $$
DECLARE
  v_def text;
  v_old text;
  v_new text;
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

  -- 1. Include team name in the generic / Ultimate Frisbee ELSE branch
  v_old := $o$ELSE 'Score: ' || v_new_s1 || ' - ' || v_new_s2$o$;
  v_new := $n$ELSE CASE
                    WHEN v_updated_side = 'home' THEN v_team1_name || ' scored · ' || v_new_s1 || ' - ' || v_new_s2
                    WHEN v_updated_side = 'away' THEN v_team2_name || ' scored · ' || v_new_s1 || ' - ' || v_new_s2
                    ELSE 'Score: ' || v_new_s1 || ' - ' || v_new_s2
                END$n$;

  IF position(v_old IN v_def) > 0 THEN
    v_def := replace(v_def, v_old, v_new);
  END IF;

  -- 2. Include team name + points delta in Basketball branch
  v_old := $o$v_event_line := '🏀 ' || COALESCE(v_period || ' · ', '') || v_new_s1 || ' - ' || v_new_s2;$o$;
  v_new := $n$v_event_line := '🏀 ' || CASE
                    WHEN v_updated_side = 'home' THEN v_team1_name || COALESCE(' (+' || v_delta || ')', '') || ' · '
                    WHEN v_updated_side = 'away' THEN v_team2_name || COALESCE(' (+' || v_delta || ')', '') || ' · '
                    ELSE ''
                END || COALESCE(v_period || ' · ', '') || v_new_s1 || ' - ' || v_new_s2;$n$;

  IF position(v_old IN v_def) > 0 THEN
    v_def := replace(v_def, v_old, v_new);
  END IF;

  EXECUTE v_def;
END $$;
