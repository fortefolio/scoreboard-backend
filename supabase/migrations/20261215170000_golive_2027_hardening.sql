-- Go-Live 2027 Hardening Migration:
-- 1. Guarantee 2027 monthly partitions for public.match_events (+ pure-SQL pg_cron auto-creator for 2028+)
-- 2. Bypass check_match_creation_rate() for service_role (unblocks large bracket/league generation)
-- 3. Add explicit WITH CHECK clause to storage.objects overlay-assets UPDATE policy

-- =============================================================================
-- 1. Match Events Partitions (2027 explicit + automated future months)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.ensure_match_events_partitions(p_months_ahead integer DEFAULT 3)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_start_month date;
  v_end_month date;
  v_cur date;
  v_next date;
  v_part_name text;
BEGIN
  -- Only run if public.match_events is actually a partitioned table
  IF NOT EXISTS (
    SELECT 1
    FROM pg_partitioned_table
    WHERE partrelid = 'public.match_events'::regclass
  ) THEN
    RETURN;
  END IF;

  -- Ensure all 12 months of 2027 exist, plus p_months_ahead from current month
  v_start_month := LEAST(date_trunc('month', now())::date, DATE '2027-01-01');
  v_end_month := GREATEST(
    (date_trunc('month', now()) + make_interval(months => GREATEST(p_months_ahead, 1)))::date,
    DATE '2027-12-01'
  );

  v_cur := v_start_month;
  WHILE v_cur <= v_end_month LOOP
    v_next := (v_cur + interval '1 month')::date;
    v_part_name := format('match_events_%s', to_char(v_cur, 'YYYY_MM'));

    IF to_regclass(format('public.%I', v_part_name)) IS NULL THEN
      -- Create standalone table first, move any matching rows out of match_events_default
      -- (otherwise CREATE/ATTACH PARTITION fails with SQLSTATE 23514), then attach.
      EXECUTE format(
        'CREATE TABLE public.%I (LIKE public.match_events INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING INDEXES)',
        v_part_name
      );

      IF to_regclass('public.match_events_default') IS NOT NULL THEN
        EXECUTE format(
          'WITH moved AS (
             DELETE FROM public.match_events_default
             WHERE created_at >= %L AND created_at < %L
             RETURNING *
           )
           INSERT INTO public.%I SELECT * FROM moved',
          (v_cur::text || ' 00:00:00+00')::timestamptz,
          (v_next::text || ' 00:00:00+00')::timestamptz,
          v_part_name
        );
      END IF;

      EXECUTE format(
        'ALTER TABLE public.match_events ATTACH PARTITION public.%I FOR VALUES FROM (%L) TO (%L)',
        v_part_name,
        (v_cur::text || ' 00:00:00+00')::timestamptz,
        (v_next::text || ' 00:00:00+00')::timestamptz
      );
    END IF;

    -- Lock down direct client access on child partition (matches parent RLS hardening)
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_part_name);
    EXECUTE format('REVOKE ALL ON public.%I FROM anon, authenticated', v_part_name);

    v_cur := v_next;
  END LOOP;
END;
$$;

SELECT public.ensure_match_events_partitions(3);

-- Schedule monthly maintenance via pg_cron for 2028+ (safe no-op if pg_cron unavailable locally)
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule(
      'ensure-match-events-partitions-monthly',
      '0 2 1 * *',
      'SELECT public.ensure_match_events_partitions(3);'
    );
  END IF;
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'pg_cron monthly partition schedule skipped: %', SQLERRM;
END;
$$;

-- =============================================================================
-- 2. Bypass check_match_creation_rate() for service_role (bracket generation)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.check_match_creation_rate()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_recent_count integer;
  v_is_pro boolean;
  v_max_per_minute integer;
BEGIN
  -- Always enforce server timestamp so clients cannot backdate created_at
  NEW.created_at := now();

  -- Trusted backend Edge Functions (e.g. generate-tournament-bracket) run as service_role
  -- and legitimately insert 66-496 matches in a single tournament/league burst.
  IF auth.role() = 'service_role' THEN
    RETURN NEW;
  END IF;

  IF NEW.organizer_id IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('match_rate_' || NEW.organizer_id::text));

  v_is_pro := public.has_active_pro_subscription(NEW.organizer_id);

  v_max_per_minute := CASE
    WHEN v_is_pro THEN 64
    ELSE 15
  END;

  SELECT count(*) INTO v_recent_count
  FROM public.matches
  WHERE organizer_id = NEW.organizer_id
    AND created_at > now() - interval '60 seconds';

  IF v_recent_count >= v_max_per_minute THEN
    RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: Maximum of % matches per minute allowed for your tier.', v_max_per_minute
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END;
$$;

-- =============================================================================
-- 3. Add explicit WITH CHECK to overlay-assets UPDATE policy
-- =============================================================================
DROP POLICY IF EXISTS "Users update own overlay assets" ON storage.objects;
CREATE POLICY "Users update own overlay assets"
  ON storage.objects FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'overlay-assets'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  )
  WITH CHECK (
    bucket_id = 'overlay-assets'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

-- =============================================================================
-- 4. Read webhook trigger settings from Supabase Vault (with GUC fallback)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.get_trigger_setting(p_name text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_val text;
BEGIN
  v_val := NULLIF(current_setting('app.settings.' || p_name, true), '');
  IF v_val IS NOT NULL THEN
    RETURN v_val;
  END IF;

  IF to_regclass('vault.decrypted_secrets') IS NOT NULL THEN
    BEGIN
      EXECUTE 'SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = $1 LIMIT 1'
        INTO v_val
        USING p_name;
    EXCEPTION
      WHEN OTHERS THEN
        RETURN NULL;
    END;
  END IF;

  RETURN NULLIF(v_val, '');
END;
$$;

REVOKE ALL ON FUNCTION public.get_trigger_setting(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.handle_notification_push()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_supabase_url text;
  v_service_key text;
  v_webhook_secret text;
  v_headers jsonb;
BEGIN
  -- Only dispatch unread notifications
  IF NEW.read_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  -- On UPDATE, skip mark-as-read or no-op updates
  IF TG_OP = 'UPDATE' THEN
    IF OLD.read_at IS NULL
       AND NEW.title IS NOT DISTINCT FROM OLD.title
       AND NEW.body IS NOT DISTINCT FROM OLD.body
       AND NEW.data IS NOT DISTINCT FROM OLD.data THEN
      RETURN NEW;
    END IF;
  END IF;

  v_supabase_url := public.get_trigger_setting('supabase_url');
  v_service_key := public.get_trigger_setting('service_role_key');
  v_webhook_secret := public.get_trigger_setting('internal_webhook_secret');

  IF v_supabase_url IS NOT NULL
     AND v_supabase_url NOT LIKE '%your-project.supabase.co%'
     AND (v_service_key IS NOT NULL OR v_webhook_secret IS NOT NULL) THEN
    v_headers := jsonb_build_object('Content-Type', 'application/json');
    IF v_service_key IS NOT NULL THEN
      v_headers := v_headers || jsonb_build_object('Authorization', 'Bearer ' || v_service_key);
    END IF;
    IF v_webhook_secret IS NOT NULL THEN
      v_headers := v_headers || jsonb_build_object('X-Webhook-Secret', v_webhook_secret);
    END IF;

    PERFORM net.http_post(
      url := rtrim(v_supabase_url, '/') || '/functions/v1/fcm-notifications',
      headers := v_headers,
      body := jsonb_build_object(
        'type', TG_OP,
        'table', 'notifications',
        'schema', 'public',
        'record', row_to_json(NEW),
        'old_record', CASE WHEN TG_OP = 'UPDATE' THEN row_to_json(OLD) ELSE NULL END
      )
    );
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.handle_new_signup()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_supabase_url text;
  v_service_key text;
BEGIN
  IF NEW.confirmation_status IS DISTINCT FROM 'confirmed' THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.confirmation_status IS NOT DISTINCT FROM 'confirmed' THEN
    RETURN NEW;
  END IF;

  IF NEW.contact_email IS NULL OR length(trim(NEW.contact_email)) = 0 THEN
    RETURN NEW;
  END IF;

  v_supabase_url := public.get_trigger_setting('supabase_url');
  v_service_key := public.get_trigger_setting('service_role_key');

  IF v_supabase_url IS NOT NULL
     AND v_service_key IS NOT NULL
     AND v_supabase_url NOT LIKE '%your-project.supabase.co%' THEN
    PERFORM net.http_post(
      url := rtrim(v_supabase_url, '/') || '/functions/v1/send-signup-email',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'Authorization', 'Bearer ' || v_service_key
      ),
      body := jsonb_build_object('record', row_to_json(NEW))
    );
  END IF;

  RETURN NEW;
END;
$$;
