-- Ops housekeeping:
-- 1. Schedule daily pg_cron cleanup for rate-limit tables (signup_rate_limits, voucher_redemption_attempts).
-- 2. Drop legacy update_tennis_score RPC (superseded by record_match_event_atomic).
-- 3. Version-control the notifications -> fcm-notifications pg_net trigger
--    (note: if an external Dashboard Database Webhook is configured on public.notifications,
--    disable it when enabling app.settings.supabase_url / service_role_key to avoid duplicate pushes).

-- 1. Daily rate-limit cleanup via pg_cron (if available)
DO $cron_cleanup$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule(
      'cleanup-rate-limit-tables',
      '30 3 * * *',
      $$
        DELETE FROM public.signup_rate_limits WHERE created_at < now() - interval '24 hours';
        DELETE FROM public.voucher_redemption_attempts WHERE attempted_at < now() - interval '24 hours';
      $$
    );
  END IF;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'cron.schedule cleanup-rate-limit-tables skipped: %', SQLERRM;
END $cron_cleanup$;

-- 2. Drop legacy update_tennis_score RPC (zero active callers)
DROP FUNCTION IF EXISTS public.update_tennis_score(UUID, INTEGER);

-- 3. Versioned pg_net push dispatch trigger for public.notifications
CREATE OR REPLACE FUNCTION public.handle_new_notification()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_supabase_url TEXT;
  v_service_key TEXT;
BEGIN
  IF NEW.read_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  v_supabase_url := NULLIF(current_setting('app.settings.supabase_url', true), '');
  v_service_key := NULLIF(current_setting('app.settings.service_role_key', true), '');

  IF v_supabase_url IS NOT NULL AND v_service_key IS NOT NULL AND v_supabase_url NOT LIKE '%your-project.supabase.co%' THEN
    PERFORM net.http_post(
      url := rtrim(v_supabase_url, '/') || '/functions/v1/fcm-notifications',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'Authorization', 'Bearer ' || v_service_key
      ),
      body := jsonb_build_object(
        'type', TG_OP,
        'table', TG_TABLE_NAME,
        'record', row_to_json(NEW),
        'old_record', CASE WHEN TG_OP = 'UPDATE' THEN row_to_json(OLD) ELSE NULL END
      )
    );
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS tr_push_notifications ON public.notifications;
CREATE TRIGGER tr_push_notifications
AFTER INSERT OR UPDATE ON public.notifications
FOR EACH ROW
EXECUTE FUNCTION public.handle_new_notification();
