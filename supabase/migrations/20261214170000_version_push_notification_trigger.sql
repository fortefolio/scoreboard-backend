-- Version-control the push notification webhook trigger in SQL so new environments
-- (local, staging, disaster recovery) do not depend on manual Dashboard webhooks.
-- NOTE: Before/after applying in production, remove any duplicate Dashboard Database
-- Webhook on public.notifications -> fcm-notifications to avoid double-sending.

CREATE OR REPLACE FUNCTION public.handle_notification_push()
RETURNS TRIGGER AS $$
DECLARE
    v_supabase_url TEXT;
    v_service_key TEXT;
    v_webhook_secret TEXT;
    v_headers JSONB;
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

    v_supabase_url := NULLIF(current_setting('app.settings.supabase_url', true), '');
    v_service_key := NULLIF(current_setting('app.settings.service_role_key', true), '');
    v_webhook_secret := NULLIF(current_setting('app.settings.internal_webhook_secret', true), '');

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
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS tr_dispatch_push_notification ON public.notifications;
CREATE TRIGGER tr_dispatch_push_notification
AFTER INSERT OR UPDATE ON public.notifications
FOR EACH ROW
EXECUTE FUNCTION public.handle_notification_push();
