-- Support match-scoped team rosters (matches.participants[i].players) and
-- non-blocking post-event player attribution (scorer, assist, substitutions).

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
    p_players,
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

GRANT EXECUTE ON FUNCTION public.update_match_rosters(uuid, int, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.update_match_event_attribution(
  p_match_id uuid,
  p_event_id uuid DEFAULT NULL,
  p_idempotency_key uuid DEFAULT NULL,
  p_attribution jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid;
  v_clean jsonb := '{}'::jsonb;
  v_key text;
  v_val text;
  v_updated jsonb;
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
      RAISE EXCEPTION 'UNAUTHORIZED: Only the assigned umpire or organizer can attribute match events.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  IF p_event_id IS NULL AND p_idempotency_key IS NULL THEN
    RAISE EXCEPTION 'INVALID_TARGET: Provide p_event_id or p_idempotency_key.'
      USING ERRCODE = '22023';
  END IF;

  IF p_attribution IS NULL OR jsonb_typeof(p_attribution) != 'object' THEN
    RAISE EXCEPTION 'INVALID_ATTRIBUTION: p_attribution must be a JSON object.'
      USING ERRCODE = '22023';
  END IF;

  FOR v_key IN SELECT unnest(ARRAY['scorer_name', 'assist_name', 'player_in', 'player_out', 'player_name']) LOOP
    IF p_attribution ? v_key THEN
      v_val := NULLIF(left(trim(COALESCE(p_attribution->>v_key, '')), 60), '');
      IF v_val IS NOT NULL THEN
        v_clean := v_clean || jsonb_build_object(v_key, v_val);
      END IF;
    END IF;
  END LOOP;

  IF p_event_id IS NOT NULL THEN
    UPDATE public.match_events
    SET event_data = event_data || v_clean
    WHERE id = p_event_id
      AND match_id = p_match_id
    RETURNING to_jsonb(match_events.*) INTO v_updated;
  ELSE
    UPDATE public.match_events
    SET event_data = event_data || v_clean
    WHERE idempotency_key = p_idempotency_key
      AND match_id = p_match_id
      AND created_at >= now() - interval '24 hours'
    RETURNING to_jsonb(match_events.*) INTO v_updated;
  END IF;

  IF v_updated IS NULL THEN
    RAISE EXCEPTION 'EVENT_NOT_FOUND: Matching event not found.'
      USING ERRCODE = 'P0002';
  END IF;

  RETURN v_updated;
END;
$$;

GRANT EXECUTE ON FUNCTION public.update_match_event_attribution(uuid, uuid, uuid, jsonb) TO authenticated;
