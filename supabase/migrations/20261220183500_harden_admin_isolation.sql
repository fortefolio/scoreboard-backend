-- Harden Admin Dashboard isolation so admin queries/policies cannot degrade skorbrd.com:
-- 1. Wrap auth.uid() in (SELECT auth.uid()) on hot-path RESTRICTIVE RLS policies.
-- 2. Add lightweight indexes on content_reports.
-- 3. Add SET statement_timeout = '5s' and merge duplicate users scans in admin_dashboard_overview().
-- 4. Add SET statement_timeout = '5s' and batched deletes in cleanup_admin_ops_logs().

-- 1. Optimize Restrictive RLS policies (per-statement initPlan instead of per-row auth.uid())
DROP POLICY IF EXISTS "Suspended users cannot create matches" ON public.matches;
CREATE POLICY "Suspended users cannot create matches"
  ON public.matches
  AS RESTRICTIVE
  FOR INSERT
  TO authenticated
  WITH CHECK (
    NOT EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.id = (SELECT auth.uid()) AND u.suspended_at IS NOT NULL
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
      WHERE u.id = (SELECT auth.uid()) AND u.suspended_at IS NOT NULL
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
      WHERE u.id = (SELECT auth.uid()) AND u.suspended_at IS NOT NULL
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
      WHERE u.id = (SELECT auth.uid()) AND u.suspended_at IS NOT NULL
    )
  );

-- 2. Indexes on content_reports for admin queue & moderation updates
CREATE INDEX IF NOT EXISTS idx_content_reports_status_created
  ON public.content_reports (status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_content_reports_entity_status
  ON public.content_reports (entity_type, entity_id, status);

-- 3. Bounded timeout + single-pass users scan in admin_dashboard_overview()
CREATE OR REPLACE FUNCTION public.admin_dashboard_overview()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET statement_timeout = '5s'
AS $$
DECLARE
  v_users_total BIGINT;
  v_users_7d BIGINT;
  v_users_30d BIGINT;
  v_users_suspended BIGINT;
  v_users_free BIGINT;
  v_users_pro BIGINT;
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
    COUNT(*) FILTER (WHERE suspended_at IS NOT NULL AND deleted_at IS NULL),
    COUNT(*) FILTER (WHERE deleted_at IS NULL AND COALESCE(subscription_tier, 'free') = 'free'),
    COUNT(*) FILTER (WHERE deleted_at IS NULL AND subscription_tier = 'pro')
  INTO v_users_total, v_users_7d, v_users_30d, v_users_suspended, v_users_free, v_users_pro
  FROM public.users;

  v_subs_by_tier := jsonb_build_object(
    'free', COALESCE(v_users_free, 0),
    'pro', COALESCE(v_users_pro, 0)
  );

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

-- 4. Bounded timeout + batched deletes in cleanup_admin_ops_logs()
CREATE OR REPLACE FUNCTION public.cleanup_admin_ops_logs()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET statement_timeout = '5s'
AS $$
BEGIN
  DELETE FROM public.webhook_events
  WHERE ctid IN (
    SELECT ctid FROM public.webhook_events
    WHERE created_at < NOW() - INTERVAL '30 days'
    LIMIT 5000
  );

  DELETE FROM public.ops_error_logs
  WHERE ctid IN (
    SELECT ctid FROM public.ops_error_logs
    WHERE created_at < NOW() - INTERVAL '30 days'
    LIMIT 5000
  );

  DELETE FROM public.admin_audit_logs
  WHERE ctid IN (
    SELECT ctid FROM public.admin_audit_logs
    WHERE created_at < NOW() - INTERVAL '30 days'
    LIMIT 5000
  );

  DELETE FROM public.daily_usage_counters
  WHERE ctid IN (
    SELECT ctid FROM public.daily_usage_counters
    WHERE metric_date < ((NOW() AT TIME ZONE 'UTC')::DATE - 30)
    LIMIT 5000
  );
END;
$$;

REVOKE ALL ON FUNCTION public.cleanup_admin_ops_logs() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cleanup_admin_ops_logs() TO service_role;
