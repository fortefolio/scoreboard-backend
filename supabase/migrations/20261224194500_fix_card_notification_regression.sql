-- Only fire yellow/red card notifications when a card count strictly increases.
-- Prevents false duplicate card notifications if a rapid subsequent stat update
-- sends a stale lower card count (IS DISTINCT FROM previously matched 1 -> 0).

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

  v_old := $o$v_cards_changed := (
            COALESCE((NEW.scores->'football'->'yellow_cards'->>'home')::INT, 0) IS DISTINCT FROM COALESCE((OLD.scores->'football'->'yellow_cards'->>'home')::INT, 0)
            OR COALESCE((NEW.scores->'football'->'yellow_cards'->>'away')::INT, 0) IS DISTINCT FROM COALESCE((OLD.scores->'football'->'yellow_cards'->>'away')::INT, 0)
            OR COALESCE((NEW.scores->'football'->'red_cards'->>'home')::INT, 0) IS DISTINCT FROM COALESCE((OLD.scores->'football'->'red_cards'->>'home')::INT, 0)
            OR COALESCE((NEW.scores->'football'->'red_cards'->>'away')::INT, 0) IS DISTINCT FROM COALESCE((OLD.scores->'football'->'red_cards'->>'away')::INT, 0)
        );$o$;

  v_new := $n$v_cards_changed := (
            COALESCE((NEW.scores->'football'->'yellow_cards'->>'home')::INT, 0) > COALESCE((OLD.scores->'football'->'yellow_cards'->>'home')::INT, 0)
            OR COALESCE((NEW.scores->'football'->'yellow_cards'->>'away')::INT, 0) > COALESCE((OLD.scores->'football'->'yellow_cards'->>'away')::INT, 0)
            OR COALESCE((NEW.scores->'football'->'red_cards'->>'home')::INT, 0) > COALESCE((OLD.scores->'football'->'red_cards'->>'home')::INT, 0)
            OR COALESCE((NEW.scores->'football'->'red_cards'->>'away')::INT, 0) > COALESCE((OLD.scores->'football'->'red_cards'->>'away')::INT, 0)
        );$n$;

  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected v_cards_changed block not found in handle_match_score_update_notification';
  END IF;

  v_def := replace(v_def, v_old, v_new);

  -- Also tighten the red-card sub-branch check so a stale red_cards decrement never shadows a yellow card increment.
  v_old := $o$COALESCE((NEW.scores->'football'->'red_cards'->>'home')::INT, 0) IS DISTINCT FROM COALESCE((OLD.scores->'football'->'red_cards'->>'home')::INT, 0)
            OR COALESCE((NEW.scores->'football'->'red_cards'->>'away')::INT, 0) IS DISTINCT FROM COALESCE((OLD.scores->'football'->'red_cards'->>'away')::INT, 0)$o$;

  v_new := $n$COALESCE((NEW.scores->'football'->'red_cards'->>'home')::INT, 0) > COALESCE((OLD.scores->'football'->'red_cards'->>'home')::INT, 0)
            OR COALESCE((NEW.scores->'football'->'red_cards'->>'away')::INT, 0) > COALESCE((OLD.scores->'football'->'red_cards'->>'away')::INT, 0)$n$;

  IF position(v_old IN v_def) > 0 THEN
    v_def := replace(v_def, v_old, v_new);
  END IF;

  EXECUTE v_def;
END $$;
