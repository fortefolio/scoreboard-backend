-- Enforce strict day filtering in get_active_match_days():
-- Do not pin all ongoing matches to today; only count the actual local day of effective_at.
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
BEGIN
  -- Validate timezone name safely; fall back to UTC if unknown
  BEGIN
    PERFORM now() AT TIME ZONE v_tz;
  EXCEPTION WHEN OTHERS THEN
    v_tz := 'UTC';
  END;

  RETURN QUERY
  SELECT DISTINCT to_char(m.effective_at AT TIME ZONE v_tz, 'YYYY-MM-DD') AS day_key
  FROM public.matches m
  WHERE m.effective_at >= p_from
    AND m.effective_at <= p_to
    AND (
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
      OR (p_status = 'scheduled' AND m.status::text IN ('scheduled', 'pending'))
      OR m.status::text = p_status
    )
  ORDER BY day_key;
END;
$$;
