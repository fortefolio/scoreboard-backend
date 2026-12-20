-- ============================================================================
-- Migration: 20261220190000_admin_overview_timeseries.sql
-- Purpose:
--   Extend `public.admin_dashboard_overview()` with:
--     - users.mau_30d (30-day active users from auth.users.last_sign_in_at)
--     - activation.creators_total (distinct organizers of matches/tournaments)
--     - alerts.failed_webhooks_24h & alerts.ops_errors_24h
--     - daily_series (30-day generate_series for users, matches, tournaments)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.admin_dashboard_overview()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_users_total BIGINT;
  v_users_7d BIGINT;
  v_users_30d BIGINT;
  v_users_mau_30d BIGINT;
  v_users_suspended BIGINT;
  v_creators_total BIGINT;
  v_matches_total BIGINT;
  v_matches_ongoing BIGINT;
  v_matches_moderated BIGINT;
  v_tournaments_total BIGINT;
  v_tournaments_ongoing BIGINT;
  v_tournaments_moderated BIGINT;
  v_open_reports BIGINT;
  v_failed_webhooks_24h BIGINT;
  v_ops_errors_24h BIGINT;
  v_db_size_bytes BIGINT;
  v_subs_by_tier JSONB;
  v_subs_by_provider JSONB;
  v_today_usage JSONB;
  v_daily_series JSONB;
BEGIN
  SELECT
    COUNT(*) FILTER (WHERE deleted_at IS NULL),
    COUNT(*) FILTER (WHERE deleted_at IS NULL AND created_at >= NOW() - INTERVAL '7 days'),
    COUNT(*) FILTER (WHERE deleted_at IS NULL AND created_at >= NOW() - INTERVAL '30 days'),
    COUNT(*) FILTER (WHERE suspended_at IS NOT NULL AND deleted_at IS NULL)
  INTO v_users_total, v_users_7d, v_users_30d, v_users_suspended
  FROM public.users;

  SELECT COUNT(*) INTO v_users_mau_30d
  FROM auth.users
  WHERE last_sign_in_at >= NOW() - INTERVAL '30 days';

  SELECT COUNT(DISTINCT org_id) INTO v_creators_total
  FROM (
    SELECT organizer_id AS org_id FROM public.matches WHERE organizer_id IS NOT NULL
    UNION
    SELECT organizer_id AS org_id FROM public.tournaments WHERE organizer_id IS NOT NULL
  ) c;

  SELECT
    COUNT(*),
    COUNT(*) FILTER (WHERE status = 'ongoing'),
    COUNT(*) FILTER (WHERE moderated_at IS NOT NULL)
  INTO v_matches_total, v_matches_ongoing, v_matches_moderated
  FROM public.matches;

  SELECT
    COUNT(*),
    COUNT(*) FILTER (WHERE status = 'ongoing'),
    COUNT(*) FILTER (WHERE moderated_at IS NOT NULL)
  INTO v_tournaments_total, v_tournaments_ongoing, v_tournaments_moderated
  FROM public.tournaments;

  SELECT COUNT(*) INTO v_open_reports
  FROM public.content_reports
  WHERE status = 'open';

  SELECT COUNT(*) INTO v_failed_webhooks_24h
  FROM public.webhook_events
  WHERE status = 'failed' AND created_at >= NOW() - INTERVAL '24 hours';

  SELECT COUNT(*) INTO v_ops_errors_24h
  FROM public.ops_error_logs
  WHERE created_at >= NOW() - INTERVAL '24 hours';

  SELECT pg_database_size(current_database()) INTO v_db_size_bytes;

  SELECT COALESCE(jsonb_object_agg(tier, cnt), '{}'::jsonb)
  INTO v_subs_by_tier
  FROM (
    SELECT COALESCE(subscription_tier, 'free') AS tier, COUNT(*) AS cnt
    FROM public.users
    WHERE deleted_at IS NULL
    GROUP BY 1
  ) t;

  SELECT COALESCE(jsonb_object_agg(provider, cnt), '{}'::jsonb)
  INTO v_subs_by_provider
  FROM (
    SELECT provider, COUNT(*) AS cnt
    FROM public.subscriptions
    WHERE status IN ('active', 'trialing')
    GROUP BY 1
  ) s;

  SELECT COALESCE(jsonb_object_agg(metric_key, count), '{}'::jsonb)
  INTO v_today_usage
  FROM public.daily_usage_counters
  WHERE metric_date = (NOW() AT TIME ZONE 'UTC')::DATE;

  WITH days AS (
    SELECT generate_series(
      (NOW() AT TIME ZONE 'UTC')::DATE - 29,
      (NOW() AT TIME ZONE 'UTC')::DATE,
      INTERVAL '1 day'
    )::DATE AS day
  ),
  u AS (
    SELECT (created_at AT TIME ZONE 'UTC')::DATE AS day, COUNT(*) AS cnt
    FROM public.users
    WHERE deleted_at IS NULL AND created_at >= (NOW() AT TIME ZONE 'UTC')::DATE - 29
    GROUP BY 1
  ),
  m AS (
    SELECT (created_at AT TIME ZONE 'UTC')::DATE AS day, COUNT(*) AS cnt
    FROM public.matches
    WHERE created_at >= (NOW() AT TIME ZONE 'UTC')::DATE - 29
    GROUP BY 1
  ),
  t AS (
    SELECT (created_at AT TIME ZONE 'UTC')::DATE AS day, COUNT(*) AS cnt
    FROM public.tournaments
    WHERE created_at >= (NOW() AT TIME ZONE 'UTC')::DATE - 29
    GROUP BY 1
  )
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'day', days.day,
        'users', COALESCE(u.cnt, 0),
        'matches', COALESCE(m.cnt, 0),
        'tournaments', COALESCE(t.cnt, 0)
      ) ORDER BY days.day
    ),
    '[]'::jsonb
  )
  INTO v_daily_series
  FROM days
  LEFT JOIN u ON u.day = days.day
  LEFT JOIN m ON m.day = days.day
  LEFT JOIN t ON t.day = days.day;

  RETURN jsonb_build_object(
    'users', jsonb_build_object(
      'total', v_users_total,
      'last_7d', v_users_7d,
      'last_30d', v_users_30d,
      'mau_30d', v_users_mau_30d,
      'suspended', v_users_suspended
    ),
    'activation', jsonb_build_object(
      'creators_total', v_creators_total
    ),
    'matches', jsonb_build_object(
      'total', v_matches_total,
      'ongoing', v_matches_ongoing,
      'moderated', v_matches_moderated
    ),
    'tournaments', jsonb_build_object(
      'total', v_tournaments_total,
      'ongoing', v_tournaments_ongoing,
      'moderated', v_tournaments_moderated
    ),
    'moderation', jsonb_build_object(
      'open_reports', v_open_reports
    ),
    'alerts', jsonb_build_object(
      'failed_webhooks_24h', v_failed_webhooks_24h,
      'ops_errors_24h', v_ops_errors_24h
    ),
    'subscriptions', jsonb_build_object(
      'by_tier', v_subs_by_tier,
      'active_by_provider', v_subs_by_provider
    ),
    'database', jsonb_build_object(
      'size_bytes', v_db_size_bytes,
      'limit_bytes', 524288000
    ),
    'today_usage', v_today_usage,
    'daily_series', v_daily_series
  );
END;
$$;
