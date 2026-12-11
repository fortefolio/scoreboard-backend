-- 1. Add generated effective_at column (COALESCE(scheduled_at, created_at)) + index
--    for fast server-side day-window queries on the homepage.
ALTER TABLE public.matches
  ADD COLUMN IF NOT EXISTS effective_at TIMESTAMPTZ
  GENERATED ALWAYS AS (COALESCE(scheduled_at, created_at)) STORED;

CREATE INDEX IF NOT EXISTS idx_matches_effective_at
  ON public.matches(effective_at DESC);

-- 2. Security-invoker RPC returning distinct active local YYYY-MM-DD day keys
--    for the Date Strip, Calendar Picker, initial fallback, and empty-day jumps.
CREATE OR REPLACE FUNCTION public.get_active_match_days(
  p_tz text DEFAULT 'UTC',
  p_sport text DEFAULT NULL,
  p_status text DEFAULT NULL,
  p_from timestamptz DEFAULT (now() - interval '180 days'),
  p_to timestamptz DEFAULT (now() + interval '180 days')
)
RETURNS TABLE(day_key text)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_tz text := COALESCE(NULLIF(trim(p_tz), ''), 'UTC');
  v_today_key text;
BEGIN
  -- Validate timezone name safely; fall back to UTC if unknown
  BEGIN
    v_today_key := to_char(now() AT TIME ZONE v_tz, 'YYYY-MM-DD');
  EXCEPTION WHEN OTHERS THEN
    v_tz := 'UTC';
    v_today_key := to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD');
  END;

  RETURN QUERY
  WITH filtered AS (
    SELECT m.status, m.effective_at
    FROM public.matches m
    WHERE (
      p_sport IS NULL
      OR p_sport = 'all'
      OR (
        p_sport = 'Beach Volleyball'
        AND m.sport_type IN ('Beach Volleyball', 'beach_volleyball')
      )
      OR m.sport_type = p_sport
    )
    AND (
      p_status IS NULL
      OR p_status = 'all'
      OR (p_status = 'scheduled' AND m.status IN ('scheduled', 'pending'))
      OR m.status::text = p_status
    )
  ),
  dated_days AS (
    SELECT DISTINCT to_char(f.effective_at AT TIME ZONE v_tz, 'YYYY-MM-DD') AS k
    FROM filtered f
    WHERE f.effective_at >= p_from AND f.effective_at <= p_to
  ),
  live_today AS (
    SELECT v_today_key AS k
    WHERE EXISTS (
      SELECT 1 FROM filtered f WHERE f.status = 'ongoing'
    )
  )
  SELECT k AS day_key FROM dated_days
  UNION
  SELECT k AS day_key FROM live_today
  ORDER BY day_key;
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_active_match_days(text, text, text, timestamptz, timestamptz)
  TO anon, authenticated;
