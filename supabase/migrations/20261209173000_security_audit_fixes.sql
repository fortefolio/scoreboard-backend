-- Security audit fixes:
-- 1. Enforce report-content Edge Function as sole insert path + serialized rate limit trigger
-- 2. Explicit REVOKE/GRANT + role guard on auto_complete_stale_matches()
-- 3. Check idempotency key (scoped to match_id) before MATCH_COMPLETED check in record_match_event_atomic()
-- 4. Server-side element allowlisting & sanitization in update_match_rosters()

-- ============================================================================
-- 1. content_reports: revoke direct authenticated INSERT + serialized rate limit trigger
-- ============================================================================
DROP POLICY IF EXISTS "Authenticated users can create reports" ON public.content_reports;
REVOKE INSERT ON public.content_reports FROM anon, authenticated;

CREATE INDEX IF NOT EXISTS idx_content_reports_reporter_created
  ON public.content_reports (reporter_id, created_at DESC);

CREATE OR REPLACE FUNCTION public.check_content_report_rate()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_hour_count integer;
  v_day_count integer;
BEGIN
  IF NEW.reporter_id IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('content_reports:' || NEW.reporter_id::text));

  SELECT count(*) INTO v_hour_count
  FROM public.content_reports
  WHERE reporter_id = NEW.reporter_id
    AND created_at > now() - interval '1 hour';

  IF v_hour_count >= 5 THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: Too many reports submitted in the last hour.'
      USING ERRCODE = 'P0001';
  END IF;

  SELECT count(*) INTO v_day_count
  FROM public.content_reports
  WHERE reporter_id = NEW.reporter_id
    AND created_at > now() - interval '24 hours';

  IF v_day_count >= 20 THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: Daily report limit reached.'
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS tr_check_content_report_rate ON public.content_reports;
CREATE TRIGGER tr_check_content_report_rate
  BEFORE INSERT ON public.content_reports
  FOR EACH ROW
  EXECUTE FUNCTION public.check_content_report_rate();

-- ============================================================================
-- 2. auto_complete_stale_matches(): explicit REVOKE/GRANT + role guard
-- ============================================================================
CREATE OR REPLACE FUNCTION public.auto_complete_stale_matches()
RETURNS int
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count int := 0;
BEGIN
  IF current_setting('role', true) IN ('anon', 'authenticated') THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Housekeeping RPC is restricted.'
      USING ERRCODE = '42501';
  END IF;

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

REVOKE ALL ON FUNCTION public.auto_complete_stale_matches() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.auto_complete_stale_matches() TO service_role;

-- ============================================================================
-- 3. record_match_event_atomic(): check (match_id, idempotency_key) before MATCH_COMPLETED
-- ============================================================================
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

  -- Check scoped idempotency BEFORE completed-status lock so retried finalizing events succeed cleanly
  IF p_idempotency_key IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.match_events
    WHERE match_id = p_match_id
      AND idempotency_key = p_idempotency_key
      AND created_at >= now() - interval '24 hours'
  ) THEN
    SELECT to_jsonb(m) INTO v_updated_match FROM public.matches m WHERE id = p_match_id;
    RETURN v_updated_match;
  END IF;

  IF v_current_status = 'completed' THEN
    RAISE EXCEPTION 'MATCH_COMPLETED: Cannot record new scoring events on a completed match.'
      USING ERRCODE = '22023';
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

-- ============================================================================
-- 4. update_match_rosters(): server-side element allowlisting & sanitization
-- ============================================================================
CREATE OR REPLACE FUNCTION public.update_match_rosters(
  p_match_id uuid,
  p_team_index int,
  p_players jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid;
  v_participants jsonb;
  v_updated jsonb;
  v_elem jsonb;
  v_clean_players jsonb := '[]'::jsonb;
  v_name text;
  v_id text;
  v_number int;
  v_role text;
  v_clean_elem jsonb;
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
      RAISE EXCEPTION 'UNAUTHORIZED: Only the assigned umpire or organizer can edit match rosters.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  IF p_team_index NOT IN (0, 1) THEN
    RAISE EXCEPTION 'INVALID_TEAM_INDEX: p_team_index must be 0 or 1.'
      USING ERRCODE = '22023';
  END IF;

  IF p_players IS NULL OR jsonb_typeof(p_players) != 'array' THEN
    RAISE EXCEPTION 'INVALID_ROSTER: p_players must be a JSON array.'
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(p_players) > 30 OR octet_length(p_players::text) > 16384 THEN
    RAISE EXCEPTION 'ROSTER_TOO_LARGE: Maximum 30 players per team (under 16KB).'
      USING ERRCODE = '22023';
  END IF;

  FOR v_elem IN SELECT value FROM jsonb_array_elements(p_players) LOOP
    IF jsonb_typeof(v_elem) != 'object' THEN
      RAISE EXCEPTION 'INVALID_ROSTER_ENTRY: Each player must be a JSON object.'
        USING ERRCODE = '22023';
    END IF;

    v_name := NULLIF(left(trim(regexp_replace(COALESCE(v_elem->>'name', ''), '[\x00-\x1F\x7F<>]', '', 'g')), 50), '');
    IF v_name IS NULL THEN
      CONTINUE;
    END IF;

    IF v_name ~* '[^\s@]+@[^\s@]+\.[^\s@]+' THEN
      RAISE EXCEPTION 'INVALID_ROSTER_ENTRY: Player names must not contain email addresses.'
        USING ERRCODE = '22023';
    END IF;

    v_id := COALESCE(
      NULLIF(regexp_replace(COALESCE(v_elem->>'id', ''), '[^a-zA-Z0-9_-]', '', 'g'), ''),
      'p-' || jsonb_array_length(v_clean_players)::text
    );
    v_id := left(v_id, 64);
    v_clean_elem := jsonb_build_object('id', v_id, 'name', v_name);

    IF v_elem ? 'number' AND jsonb_typeof(v_elem->'number') = 'number' THEN
      IF (v_elem->>'number') ~ '^\d{1,2}$' THEN
        v_number := (v_elem->>'number')::int;
        IF v_number >= 0 AND v_number <= 99 THEN
          v_clean_elem := v_clean_elem || jsonb_build_object('number', v_number);
        END IF;
      END IF;
    END IF;

    IF v_elem ? 'role' AND (v_elem->>'role') IN ('starter', 'sub') THEN
      v_role := v_elem->>'role';
      v_clean_elem := v_clean_elem || jsonb_build_object('role', v_role);
    END IF;

    v_clean_players := v_clean_players || jsonb_build_array(v_clean_elem);
  END LOOP;

  SELECT participants INTO v_participants
  FROM public.matches
  WHERE id = p_match_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'MATCH_NOT_FOUND: Match does not exist.'
      USING ERRCODE = 'P0002';
  END IF;

  IF v_participants IS NULL OR jsonb_typeof(v_participants) != 'array' OR jsonb_array_length(v_participants) <= p_team_index THEN
    RAISE EXCEPTION 'INVALID_PARTICIPANTS: Match participant slot missing.'
      USING ERRCODE = '22023';
  END IF;

  v_participants := jsonb_set(
    v_participants,
    ARRAY[p_team_index::text, 'players'],
    v_clean_players,
    true
  );

  UPDATE public.matches
  SET participants = v_participants,
      updated_at = now()
  WHERE id = p_match_id
  RETURNING participants INTO v_updated;

  RETURN v_updated;
END;
$$;
