-- Deduplicate tournament signup emails:
-- Do not fire send-signup-email on pending_confirmation inserts (tournament-signup
-- Edge Function sends the double-opt-in confirmation email). Only fire once the
-- participant is confirmed (either direct confirmed insert or confirmation transition).

CREATE OR REPLACE FUNCTION public.handle_new_signup()
RETURNS TRIGGER AS $$
DECLARE
    v_supabase_url TEXT;
    v_service_key TEXT;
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

    v_supabase_url := NULLIF(current_setting('app.settings.supabase_url', true), '');
    v_service_key := NULLIF(current_setting('app.settings.service_role_key', true), '');

    -- Only invoke pg_net if valid project settings are configured
    IF v_supabase_url IS NOT NULL AND v_service_key IS NOT NULL AND v_supabase_url NOT LIKE '%your-project.supabase.co%' THEN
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
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS tr_send_signup_email ON public.tournament_participants;
CREATE TRIGGER tr_send_signup_email
AFTER INSERT OR UPDATE OF confirmation_status ON public.tournament_participants
FOR EACH ROW
EXECUTE FUNCTION public.handle_new_signup();
