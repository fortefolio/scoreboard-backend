-- Advisor security & performance fixes:
-- 1. Wrap auth.uid() in (SELECT auth.uid()) on subscriptions, voucher_redemptions, and follows policies.
-- 2. Add missing foreign-key index on public.vouchers(created_by).
-- 3. Lock search_path on public.calculate_tennis_score.
-- 4. Revoke direct PUBLIC/anon/authenticated execution on admin/internal/trigger SECURITY DEFINER functions.

-- 1. Auth RLS Initialization Plan fixes
DROP POLICY IF EXISTS "Users can view their own subscriptions" ON public.subscriptions;
CREATE POLICY "Users can view their own subscriptions"
  ON public.subscriptions
  FOR SELECT
  TO authenticated
  USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "Users can view their own voucher redemptions" ON public.voucher_redemptions;
CREATE POLICY "Users can view their own voucher redemptions"
  ON public.voucher_redemptions
  FOR SELECT
  TO authenticated
  USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "Users can update their own follows" ON public.follows;
CREATE POLICY "Users can update their own follows"
  ON public.follows
  FOR UPDATE
  TO authenticated
  USING ((SELECT auth.uid()) = user_id)
  WITH CHECK ((SELECT auth.uid()) = user_id);

-- 2. Missing FK index on public.vouchers(created_by)
CREATE INDEX IF NOT EXISTS idx_vouchers_created_by
  ON public.vouchers (created_by);

-- 3. Immutable search_path on calculate_tennis_score
ALTER FUNCTION public.calculate_tennis_score(JSONB, INT, JSONB)
  SET search_path = '';

-- 4. Revoke direct RPC execution on internal/admin/trigger SECURITY DEFINER functions
DO $$
DECLARE
  v_sig TEXT;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY[
    'public.admin_dashboard_overview()',
    'public.cleanup_admin_ops_logs()',
    'public.ensure_match_events_partitions(integer)',
    'public.increment_daily_usage_counter(text, integer)',
    'public.handle_new_user()',
    'public.handle_new_signup()',
    'public.handle_notification_push()',
    'public.handle_match_score_update_notification()',
    'public.handle_match_completion_notification()',
    'public.handle_umpire_invitation()',
    'public.handle_match_umpire_default()',
    'public.check_match_creation_rate()',
    'public.check_content_report_rate()',
    'public.check_match_organizer_immutable()',
    'public.check_match_score_and_status_mutation()',
    'public.check_match_tournament_ownership()',
    'public.check_tournament_participant_limit()'
  ]
  LOOP
    IF to_regprocedure(v_sig) IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', v_sig);
    END IF;
  END LOOP;
END $$;
