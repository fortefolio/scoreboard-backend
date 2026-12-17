-- Auto-accept umpire_invite_status when the organizer/caller assigns themselves
-- (either on match creation or via appoint_match_umpire) and skip self-invite notifications.

CREATE OR REPLACE FUNCTION public.handle_umpire_invitation()
RETURNS TRIGGER AS $$
DECLARE
    v_team1_name TEXT;
    v_team2_name TEXT;
    v_tournament_name TEXT := 'Standalone Match';
BEGIN
    IF (TG_OP = 'INSERT' AND NEW.umpire_id IS NOT NULL) OR
       (TG_OP = 'UPDATE' AND NEW.umpire_id IS NOT NULL AND (OLD.umpire_id IS NULL OR OLD.umpire_id <> NEW.umpire_id)) THEN

        IF NEW.umpire_id = auth.uid() OR (TG_OP = 'INSERT' AND NEW.umpire_id = NEW.organizer_id) THEN
            NEW.umpire_invite_status := 'accepted';
            RETURN NEW;
        END IF;

        v_team1_name := COALESCE(NEW.participants->0->>'name', 'Team 1');
        v_team2_name := COALESCE(NEW.participants->1->>'name', 'Team 2');

        IF NEW.tournament_id IS NOT NULL THEN
            SELECT name INTO v_tournament_name
            FROM public.tournaments
            WHERE id = NEW.tournament_id;
        END IF;

        NEW.umpire_invite_status := 'pending';

        INSERT INTO public.notifications (user_id, title, body, data)
        VALUES (
            NEW.umpire_id,
            'New Umpire Invitation',
            'You have been invited to score: ' || v_team1_name || ' vs ' || v_team2_name,
            jsonb_build_object(
                'type', 'umpire_invitation',
                'match_id', NEW.id,
                'link', '/match/' || NEW.id,
                'match_details', jsonb_build_object(
                    'teams', v_team1_name || ' vs ' || v_team2_name,
                    'tournament', v_tournament_name,
                    'scheduled_at', NEW.scheduled_at
                )
            )
        );
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth;
