-- 1. Prevent mutating score/events on already-completed matches in record_match_event_atomic()
--    (Post-match scorer/assist attribution uses update_match_event_attribution() separately.)
CREATE OR REPLACE FUNCTION public.record_match_event_atomic(
  p_match_id uuid,
  p_idempotency_key uuid,
  p_new_scores jsonb,
  p_event_data jsonb,
  p_new_status public.match_status DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_updated_match jsonb;
  v_user_id uuid;
  v_current_status public.match_status;
  v_broadcast_payload jsonb;
BEGIN
  IF current_setting('role', true) != 'service_role' THEN
    v_user_id := (SELECT auth.uid());
    IF v_user_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.matches
      WHERE id = p_match_id
        AND (
          organizer_id = v_user_id
          OR (umpire_id = v_user_id AND umpire_invite_status = 'accepted')
        )
    ) THEN
      RAISE EXCEPTION 'UNAUTHORIZED_SCORER: Only the assigned umpire or organizer can score this match.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  IF p_event_data IS NULL OR jsonb_typeof(p_event_data) != 'object' OR octet_length(p_event_data::text) > 16384 THEN
    RAISE EXCEPTION 'INVALID_EVENT_DATA: Event data must be a JSON object under 16KB.'
      USING ERRCODE = '22023';
  END IF;

  IF p_new_scores IS NOT NULL AND (jsonb_typeof(p_new_scores) != 'object' OR octet_length(p_new_scores::text) > 16384) THEN
    RAISE EXCEPTION 'INVALID_SCORES: Scores payload must be a JSON object under 16KB.'
      USING ERRCODE = '22023';
  END IF;

  SELECT status INTO v_current_status
  FROM public.matches
  WHERE id = p_match_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'MATCH_NOT_FOUND: Match does not exist.'
      USING ERRCODE = 'P0002';
  END IF;

  IF v_current_status = 'completed' THEN
    RAISE EXCEPTION 'MATCH_COMPLETED: Cannot record new scoring events on a completed match.'
      USING ERRCODE = '22023';
  END IF;

  IF p_idempotency_key IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.match_events
    WHERE idempotency_key = p_idempotency_key
      AND created_at >= now() - interval '24 hours'
  ) THEN
    SELECT to_jsonb(m) INTO v_updated_match FROM public.matches m WHERE id = p_match_id;
    RETURN v_updated_match;
  END IF;

  INSERT INTO public.match_events (match_id, idempotency_key, event_data, created_at)
  VALUES (p_match_id, p_idempotency_key, p_event_data, now());

  UPDATE public.matches
  SET
    scores = COALESCE(p_new_scores, scores),
    status = COALESCE(p_new_status, status),
    updated_at = now()
  WHERE id = p_match_id
  RETURNING to_jsonb(matches.*) INTO v_updated_match;

  v_broadcast_payload := jsonb_build_object(
    'match_id', p_match_id,
    'scores', COALESCE(p_new_scores, v_updated_match->'scores'),
    'status', v_updated_match->>'status',
    'event_data', p_event_data
  );

  BEGIN
    PERFORM realtime.send(
      v_broadcast_payload,
      'score_update',
      'match:' || p_match_id::text,
      false
    );
    PERFORM realtime.send(
      v_broadcast_payload,
      'SCORE_UPDATED',
      'match:' || p_match_id::text,
      false
    );
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;

  RETURN v_updated_match;
END;
$$;

-- 2. Auto-complete stale ongoing matches (standalone, group stage, and league matches only;
--    knockout bracket matches are skipped so organizers can resolve penalties/walkovers).
CREATE OR REPLACE FUNCTION public.auto_complete_stale_matches()
RETURNS int
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count int := 0;
BEGIN
  UPDATE public.matches m
  SET
    status = 'completed',
    scores = CASE
      WHEN m.scores ? 'football' THEN
        jsonb_set(m.scores, '{football,is_clock_running}', 'false'::jsonb, false)
      WHEN m.scores ? 'basketball' THEN
        jsonb_set(m.scores, '{basketball,is_clock_running}', 'false'::jsonb, false)
      ELSE m.scores
    END,
    updated_at = now()
  WHERE m.status = 'ongoing'
    AND (
      m.tournament_id IS NULL
      OR m.group_label IS NOT NULL
      OR COALESCE(
        (SELECT t.settings->>'format' FROM public.tournaments t WHERE t.id = m.tournament_id),
        'knockout'
      ) = 'league'
    )
    AND (
      (m.scores->'football'->>'period' = 'Fim do Jogo' AND m.updated_at < now() - interval '30 minutes')
      OR (m.sport_type IN ('Tennis', 'Padel') AND m.updated_at < now() - interval '6 hours')
      OR (m.sport_type NOT IN ('Tennis', 'Padel') AND m.updated_at < now() - interval '4 hours')
    );

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule(
      'auto-complete-stale-matches',
      '*/30 * * * *',
      $cron$SELECT public.auto_complete_stale_matches();$cron$
    );
  END IF;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'cron.schedule auto-complete-stale-matches skipped: %', SQLERRM;
END $$;
