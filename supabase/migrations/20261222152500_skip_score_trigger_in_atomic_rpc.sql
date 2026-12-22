-- Single source of truth for scoring:
-- When record_match_event_atomic() already supplies p_new_scores, set a
-- transaction-local flag so the legacy tr_update_match_score trigger
-- (update_match_score()) skips recalculating the score on the same tap.
-- Direct inserts into match_events and meta-events (p_new_scores IS NULL)
-- continue to run through update_match_score() unchanged.

DO $$
DECLARE
  v_def text;
  v_target text;
  v_replacement text;
BEGIN
  -- 1. Patch record_match_event_atomic() to set transaction-local skip flag
  SELECT pg_get_functiondef(p.oid)
  INTO v_def
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = 'record_match_event_atomic'
  LIMIT 1;

  IF v_def IS NULL THEN
    RAISE EXCEPTION 'record_match_event_atomic not found';
  END IF;

  IF position('scoreboard.skip_score_trigger' IN v_def) = 0 THEN
    v_target := 'INSERT INTO public.match_events (match_id, idempotency_key, event_data, created_at)';
    IF position(v_target IN v_def) = 0 THEN
      RAISE EXCEPTION 'Expected INSERT statement not found in record_match_event_atomic';
    END IF;
    v_replacement := $r$IF p_new_scores IS NOT NULL THEN
    PERFORM set_config('scoreboard.skip_score_trigger', 'true', true);
  END IF;

  INSERT INTO public.match_events (match_id, idempotency_key, event_data, created_at)$r$;
    EXECUTE replace(v_def, v_target, v_replacement);
  END IF;

  -- 2. Patch update_match_score() to return early when skip flag is set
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

  IF position('scoreboard.skip_score_trigger' IN v_def) = 0 THEN
    v_target := 'BEGIN';
    IF position(v_target IN v_def) = 0 THEN
      RAISE EXCEPTION 'Expected BEGIN block not found in update_match_score';
    END IF;
    v_replacement := $r$BEGIN
    IF current_setting('scoreboard.skip_score_trigger', true) = 'true' THEN
        RETURN NEW;
    END IF;$r$;
    EXECUTE regexp_replace(v_def, 'BEGIN', v_replacement);
  END IF;
END $$;
