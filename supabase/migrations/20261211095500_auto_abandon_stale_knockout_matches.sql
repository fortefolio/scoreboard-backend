-- Update auto_complete_stale_matches() to:
-- 1. Auto-complete stale standalone, group-stage, and league matches as 'completed' (after 30m/4h/6h).
-- 2. Auto-mark stale knockout bracket matches as 'abandoned' after 24h of inactivity
--    so zombie Live matches clear out without falsely declaring a winner or advancing brackets.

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

  GET DIAGNOSTICS v_completed_count = ROW_COUNT;

  -- 2. Knockout bracket matches inactive for > 24h -> 'abandoned'
  UPDATE public.matches m
  SET
    status = 'abandoned',
    scores = CASE
      WHEN m.scores ? 'football' THEN
        jsonb_set(m.scores, '{football,is_clock_running}', 'false'::jsonb, false)
      WHEN m.scores ? 'basketball' THEN
        jsonb_set(m.scores, '{basketball,is_clock_running}', 'false'::jsonb, false)
      ELSE m.scores
    END,
    updated_at = now()
  WHERE m.status = 'ongoing'
    AND m.tournament_id IS NOT NULL
    AND m.group_label IS NULL
    AND COALESCE(
      (SELECT t.settings->>'format' FROM public.tournaments t WHERE t.id = m.tournament_id),
      'knockout'
    ) != 'league'
    AND m.updated_at < now() - interval '24 hours';

  GET DIAGNOSTICS v_abandoned_count = ROW_COUNT;

  RETURN v_completed_count + v_abandoned_count;
END;
$$;

REVOKE ALL ON FUNCTION public.auto_complete_stale_matches() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.auto_complete_stale_matches() TO service_role;

-- Ensure pg_cron schedule is registered if available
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

-- One-time cleanup of any existing stale ongoing matches
SELECT public.auto_complete_stale_matches();
