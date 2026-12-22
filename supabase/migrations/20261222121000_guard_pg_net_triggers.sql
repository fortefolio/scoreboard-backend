-- Guard pg_net HTTP webhook calls in trigger functions so a missing pg_net
-- extension (e.g., local Postgres / CI) never rolls back match scoring or signups.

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
  IF NEW.read_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.read_at IS NULL
       AND NEW.title IS NOT DISTINCT FROM OLD.title
       AND NEW.body IS NOT DISTINCT FROM OLD.body
       AND NEW.data IS NOT DISTINCT FROM OLD.data THEN
      RETURN NEW;
    END IF;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_net') THEN
    RETURN NEW;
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

  IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_net') THEN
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
