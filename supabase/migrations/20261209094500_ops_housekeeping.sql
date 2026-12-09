-- Ops housekeeping:
-- 1. Schedule daily pg_cron cleanup for rate-limit tables (signup_rate_limits, voucher_redemption_attempts).
-- 2. Drop legacy update_tennis_score RPC (superseded by record_match_event_atomic).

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
