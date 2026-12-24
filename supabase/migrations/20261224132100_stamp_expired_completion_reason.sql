-- Stamp scores.completion_reason = 'expired' when auto_complete_stale_matches()
-- closes an unfinished match after inactivity (4h non-racket, 6h Tennis/Padel, 24h knockout).
-- Matches that already reached full time ('Fim do Jogo' + 30m) remain plain 'completed'.

CREATE OR REPLACE FUNCTION public.auto_complete_stale_matches()
RETURNS int
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_completed_count int := 0;
  v_abandoned_count int := 0;
BEGIN
  IF current_setting('role', true) IN ('anon', 'authenticated') THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Housekeeping RPC is restricted.'
      USING ERRCODE = '42501';
  END IF;

  -- 1. Standalone, group-stage, and league matches -> 'completed'
  UPDATE public.matches m
  SET
    status = 'completed',
    scores = CASE
      WHEN m.scores->'football'->>'period' = 'Fim do Jogo' THEN
        jsonb_set(COALESCE(m.scores, '{}'::jsonb), '{football,is_clock_running}', 'false'::jsonb, false)
      WHEN m.scores ? 'football' THEN
        jsonb_set(
          jsonb_set(COALESCE(m.scores, '{}'::jsonb), '{football,is_clock_running}', 'false'::jsonb, false),
          '{completion_reason}',
          '"expired"'::jsonb,
          true
        )
      WHEN m.scores ? 'basketball' THEN
        jsonb_set(
          jsonb_set(COALESCE(m.scores, '{}'::jsonb), '{basketball,is_clock_running}', 'false'::jsonb, false),
          '{completion_reason}',
          '"expired"'::jsonb,
          true
        )
      ELSE
        jsonb_set(COALESCE(m.scores, '{}'::jsonb), '{completion_reason}', '"expired"'::jsonb, true)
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

  GET DIAGNOSTICS v_completed_count = ROW_COUNT;

  -- 2. Knockout bracket matches inactive for > 24h -> 'abandoned' with completion_reason = 'expired'
  UPDATE public.matches m
  SET
    status = 'abandoned',
    scores = CASE
      WHEN m.scores ? 'football' THEN
        jsonb_set(
          jsonb_set(COALESCE(m.scores, '{}'::jsonb), '{football,is_clock_running}', 'false'::jsonb, false),
          '{completion_reason}',
          '"expired"'::jsonb,
          true
        )
      WHEN m.scores ? 'basketball' THEN
        jsonb_set(
          jsonb_set(COALESCE(m.scores, '{}'::jsonb), '{basketball,is_clock_running}', 'false'::jsonb, false),
          '{completion_reason}',
          '"expired"'::jsonb,
          true
        )
      ELSE
        jsonb_set(COALESCE(m.scores, '{}'::jsonb), '{completion_reason}', '"expired"'::jsonb, true)
    END,
    updated_at = now()
  WHERE m.status = 'ongoing'
    AND m.tournament_id IS NOT NULL
    AND m.group_label IS NULL
    AND COALESCE(
      (SELECT t.settings->>'format' FROM public.tournaments t WHERE t.id = m.tournament_id),
      'knockout'
    ) <> 'league'
    AND m.updated_at < now() - interval '24 hours';

  GET DIAGNOSTICS v_abandoned_count = ROW_COUNT;

  RETURN v_completed_count + v_abandoned_count;
END;
$$;

REVOKE ALL ON FUNCTION public.auto_complete_stale_matches() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.auto_complete_stale_matches() TO service_role;
