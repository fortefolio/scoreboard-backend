-- ============================================================================
-- Migration: 20261220150000_admin_dashboard_and_moderation.sql
-- Purpose:
--   1. Admin Dashboard telemetry & ops tables (daily_usage_counters,
--      webhook_events, ops_error_logs, admin_audit_logs) with 30-day TTL.
--   2. Moderation columns on users (suspension), matches & tournaments
--      (soft-hide/removal), and content_reports triage metadata.
--   3. Restrictive RLS preventing suspended users from creating/updating matches
--      or tournaments.
--   4. Aggregated `admin_dashboard_overview()` RPC (service_role only).
-- ============================================================================

-- 1. Daily Usage Counters (for Resend, Webhooks, Push, etc.)
CREATE TABLE IF NOT EXISTS public.daily_usage_counters (
  metric_date DATE NOT NULL DEFAULT (NOW() AT TIME ZONE 'UTC')::DATE,
  metric_key TEXT NOT NULL,
  count BIGINT NOT NULL DEFAULT 0,
  alert_sent BOOLEAN NOT NULL DEFAULT FALSE,
  last_alerted_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (metric_date, metric_key)
);

ALTER TABLE public.daily_usage_counters ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.increment_daily_usage_counter(
  p_metric_key TEXT,
  p_delta INT DEFAULT 1
)
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count BIGINT;
BEGIN
  INSERT INTO public.daily_usage_counters (metric_date, metric_key, count, updated_at)
  VALUES ((NOW() AT TIME ZONE 'UTC')::DATE, p_metric_key, GREATEST(p_delta, 0), NOW())
  ON CONFLICT (metric_date, metric_key)
  DO UPDATE SET
    count = public.daily_usage_counters.count + GREATEST(p_delta, 0),
    updated_at = NOW()
  RETURNING count INTO v_count;

  RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION public.increment_daily_usage_counter(TEXT, INT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.increment_daily_usage_counter(TEXT, INT) TO service_role;

-- 2. Webhook Events (Stripe & RevenueCat high-signal log)
CREATE TABLE IF NOT EXISTS public.webhook_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  provider TEXT NOT NULL CHECK (provider IN ('stripe', 'revenuecat')),
  event_id TEXT,
  event_type TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('processed', 'failed')),
  error_message TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_webhook_events_created_at
  ON public.webhook_events (created_at DESC);

ALTER TABLE public.webhook_events ENABLE ROW LEVEL SECURITY;

-- 3. Ops Error Logs (failures only: Resend, FCM/APNs/WebPush, etc.)
CREATE TABLE IF NOT EXISTS public.ops_error_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  source TEXT NOT NULL,
  message TEXT NOT NULL,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_ops_error_logs_created_at
  ON public.ops_error_logs (created_at DESC);

ALTER TABLE public.ops_error_logs ENABLE ROW LEVEL SECURITY;

-- 4. Admin Audit Logs (every write action from scoreboard-admin)
CREATE TABLE IF NOT EXISTS public.admin_audit_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  admin_email TEXT NOT NULL,
  action TEXT NOT NULL,
  target_type TEXT NOT NULL CHECK (target_type IN ('user', 'match', 'tournament', 'report', 'system')),
  target_id TEXT NOT NULL,
  reason TEXT NOT NULL,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_admin_audit_logs_created_at
  ON public.admin_audit_logs (created_at DESC);

ALTER TABLE public.admin_audit_logs ENABLE ROW LEVEL SECURITY;

-- 5. Moderation Columns
ALTER TABLE public.users
  ADD COLUMN IF NOT EXISTS suspended_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS suspended_reason TEXT,
  ADD COLUMN IF NOT EXISTS suspended_by TEXT;

ALTER TABLE public.matches
  ADD COLUMN IF NOT EXISTS moderated_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS moderation_reason TEXT;

ALTER TABLE public.tournaments
  ADD COLUMN IF NOT EXISTS moderated_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS moderation_reason TEXT;

ALTER TABLE public.content_reports
  ADD COLUMN IF NOT EXISTS reviewed_by TEXT,
  ADD COLUMN IF NOT EXISTS reviewed_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS resolution_note TEXT;

-- 6. Restrictive RLS: Suspended users cannot create or modify matches/tournaments
DROP POLICY IF EXISTS "Suspended users cannot create matches" ON public.matches;
CREATE POLICY "Suspended users cannot create matches"
  ON public.matches
  AS RESTRICTIVE
  FOR INSERT
  TO authenticated
  WITH CHECK (
    NOT EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.id = auth.uid() AND u.suspended_at IS NOT NULL
    )
  );

DROP POLICY IF EXISTS "Suspended users cannot update matches" ON public.matches;
CREATE POLICY "Suspended users cannot update matches"
  ON public.matches
  AS RESTRICTIVE
  FOR UPDATE
  TO authenticated
  USING (
    NOT EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.id = auth.uid() AND u.suspended_at IS NOT NULL
    )
  );

DROP POLICY IF EXISTS "Suspended users cannot create tournaments" ON public.tournaments;
CREATE POLICY "Suspended users cannot create tournaments"
  ON public.tournaments
  AS RESTRICTIVE
  FOR INSERT
  TO authenticated
  WITH CHECK (
    NOT EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.id = auth.uid() AND u.suspended_at IS NOT NULL
    )
  );

DROP POLICY IF EXISTS "Suspended users cannot update tournaments" ON public.tournaments;
CREATE POLICY "Suspended users cannot update tournaments"
  ON public.tournaments
  AS RESTRICTIVE
  FOR UPDATE
  TO authenticated
  USING (
    NOT EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.id = auth.uid() AND u.suspended_at IS NOT NULL
    )
  );

-- 7. Aggregated Admin Overview RPC (service_role only)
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
  v_users_suspended BIGINT;
  v_matches_total BIGINT;
  v_matches_ongoing BIGINT;
  v_matches_moderated BIGINT;
  v_tournaments_total BIGINT;
  v_tournaments_ongoing BIGINT;
  v_tournaments_moderated BIGINT;
  v_open_reports BIGINT;
  v_db_size_bytes BIGINT;
  v_subs_by_tier JSONB;
  v_subs_by_provider JSONB;
  v_today_usage JSONB;
BEGIN
  SELECT
    COUNT(*) FILTER (WHERE deleted_at IS NULL),
    COUNT(*) FILTER (WHERE deleted_at IS NULL AND created_at >= NOW() - INTERVAL '7 days'),
    COUNT(*) FILTER (WHERE deleted_at IS NULL AND created_at >= NOW() - INTERVAL '30 days'),
    COUNT(*) FILTER (WHERE suspended_at IS NOT NULL AND deleted_at IS NULL)
  INTO v_users_total, v_users_7d, v_users_30d, v_users_suspended
  FROM public.users;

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

  RETURN jsonb_build_object(
    'users', jsonb_build_object(
      'total', v_users_total,
      'last_7d', v_users_7d,
      'last_30d', v_users_30d,
      'suspended', v_users_suspended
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
    'subscriptions', jsonb_build_object(
      'by_tier', v_subs_by_tier,
      'active_by_provider', v_subs_by_provider
    ),
    'database', jsonb_build_object(
      'size_bytes', v_db_size_bytes,
      'limit_bytes', 524288000
    ),
    'today_usage', v_today_usage
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_dashboard_overview() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_dashboard_overview() TO service_role;

-- 8. 30-Day TTL Cleanup Function (+ pg_cron if installed)
CREATE OR REPLACE FUNCTION public.cleanup_admin_ops_logs()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  DELETE FROM public.webhook_events WHERE created_at < NOW() - INTERVAL '30 days';
  DELETE FROM public.ops_error_logs WHERE created_at < NOW() - INTERVAL '30 days';
  DELETE FROM public.admin_audit_logs WHERE created_at < NOW() - INTERVAL '30 days';
  DELETE FROM public.daily_usage_counters WHERE metric_date < ((NOW() AT TIME ZONE 'UTC')::DATE - 30);
END;
$$;

REVOKE ALL ON FUNCTION public.cleanup_admin_ops_logs() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cleanup_admin_ops_logs() TO service_role;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule(
      'cleanup-admin-ops-logs',
      '0 3 * * *',
      'SELECT public.cleanup_admin_ops_logs();'
    );
  END IF;
EXCEPTION WHEN OTHERS THEN
  NULL;
END;
$$;
