-- Fix update_match_score() trigger missing default rules for 'volleyball' and
-- 'beach_volleyball'. Previously, calculate_volleyball_score() defaulted
-- indoor Volleyball to max_sets = 3 (deciding set target = 15), so at >= 15
-- points in Set 3 with a 2+ point lead the AFTER INSERT trigger prematurely
-- set matches.status = 'completed' even though record_match_event_atomic()
-- was scoring Best of 5 (p_new_status = NULL, match_won = false).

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
    AND p.proname = 'update_match_score'
  LIMIT 1;

  IF v_def IS NULL THEN
    RAISE EXCEPTION 'update_match_score not found';
  END IF;

  v_old := $match$IF v_sport_key = 'pickleball' THEN$match$;
  v_new := $replace$IF v_sport_key = 'volleyball' THEN
                    IF NOT (v_rules ? 'points_per_set') THEN v_rules := jsonb_set(v_rules, '{points_per_set}', '25'::jsonb); END IF;
                    IF NOT (v_rules ? 'deciding_set_points') THEN v_rules := jsonb_set(v_rules, '{deciding_set_points}', '15'::jsonb); END IF;
                    IF NOT (v_rules ? 'max_sets') THEN v_rules := jsonb_set(v_rules, '{max_sets}', '5'::jsonb); END IF;
                ELSIF v_sport_key = 'beach_volleyball' THEN
                    IF NOT (v_rules ? 'points_per_set') THEN v_rules := jsonb_set(v_rules, '{points_per_set}', '21'::jsonb); END IF;
                    IF NOT (v_rules ? 'deciding_set_points') THEN v_rules := jsonb_set(v_rules, '{deciding_set_points}', '15'::jsonb); END IF;
                    IF NOT (v_rules ? 'max_sets') THEN v_rules := jsonb_set(v_rules, '{max_sets}', '3'::jsonb); END IF;
                ELSIF v_sport_key = 'pickleball' THEN$replace$;

  IF position('IF v_sport_key = ''volleyball'' THEN' IN v_def) > 0 THEN
    RAISE NOTICE 'update_match_score already has volleyball defaults';
    RETURN;
  END IF;

  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected pickleball branch not found in update_match_score';
  END IF;

  EXECUTE replace(v_def, v_old, v_new);
END $$;
