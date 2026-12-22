-- Raise p_new_scores size cap in record_match_event_atomic() from 16KB to 128KB
-- so full multi-set Volleyball/Tennis/Padel matches with point-by-point rally
-- histories do not hit INVALID_SCORES mid-match (e.g., at 25-24 in Set 1).

DO $$
DECLARE
  v_def text;
  v_updated text;
BEGIN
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

  v_updated := replace(
    v_def,
    'octet_length(p_new_scores::text) > 16384',
    'octet_length(p_new_scores::text) > 131072'
  );
  v_updated := replace(
    v_updated,
    'Scores payload must be a JSON object under 16KB.',
    'Scores payload must be a JSON object under 128KB.'
  );

  IF v_updated = v_def THEN
    RAISE NOTICE 'record_match_event_atomic already updated or cap expression not found';
    RETURN;
  END IF;

  EXECUTE v_updated;
END $$;
