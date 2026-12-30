-- Verifies RLS policies + column-level GRANT/REVOKE under real `authenticated` and `anon` roles.
-- Catches `42501 permission denied` regressions like RLS policies querying revoked columns.

BEGIN;

DO $$
DECLARE
    v_user_id UUID := gen_random_uuid();
    v_suspended_id UUID := gen_random_uuid();
    v_match_id UUID := gen_random_uuid();
    v_tournament_id UUID := gen_random_uuid();
    v_failed BOOLEAN;
BEGIN
    -- Seed test users as postgres
    INSERT INTO auth.users (id, email) VALUES
        (v_user_id, 'rls_ok@test.local'),
        (v_suspended_id, 'rls_suspended@test.local');

    INSERT INTO public.users (id, email, username, subscription_tier, suspended_at) VALUES
        (v_user_id, 'rls_ok@test.local', 'rls_ok_ci', 'pro', NULL),
        (v_suspended_id, 'rls_suspended@test.local', 'rls_susp_ci', 'free', now())
    ON CONFLICT (id) DO UPDATE SET
        subscription_tier = EXCLUDED.subscription_tier,
        suspended_at = EXCLUDED.suspended_at;

    -- 1. Normal authenticated user can create & update matches and tournaments
    PERFORM set_config('request.jwt.claim.sub', v_user_id::text, true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    INSERT INTO public.matches (id, organizer_id, sport_type, status, participants)
    VALUES (v_match_id, v_user_id, 'Football', 'scheduled', '[{"name":"A"},{"name":"B"}]'::jsonb);

    UPDATE public.matches
    SET status = 'ongoing'
    WHERE id = v_match_id;

    INSERT INTO public.tournaments (id, organizer_id, name, sport_type, status)
    VALUES (v_tournament_id, v_user_id, 'RLS CI Cup', 'Padel', 'scheduled');

    UPDATE public.tournaments
    SET status = 'ongoing'
    WHERE id = v_tournament_id;

    -- 2. Column-level REVOKE on public.users.suspended_at must still hold for authenticated
    v_failed := false;
    BEGIN
        PERFORM suspended_at FROM public.users WHERE id = v_user_id;
    EXCEPTION WHEN insufficient_privilege THEN
        v_failed := true;
    END;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'Expected insufficient_privilege when authenticated selects public.users.suspended_at';
    END IF;

    -- 3. Suspended authenticated user MUST be blocked from creating matches/tournaments
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.sub', v_suspended_id::text, true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    v_failed := false;
    BEGIN
        INSERT INTO public.matches (id, organizer_id, sport_type, status, participants)
        VALUES (gen_random_uuid(), v_suspended_id, 'Football', 'scheduled', '[{"name":"A"},{"name":"B"}]'::jsonb);
    EXCEPTION WHEN insufficient_privilege THEN
        v_failed := true;
    END;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'Expected suspended user match INSERT to be blocked by RLS';
    END IF;

    v_failed := false;
    BEGIN
        INSERT INTO public.tournaments (id, organizer_id, name, sport_type, status)
        VALUES (gen_random_uuid(), v_suspended_id, 'Blocked Cup', 'Padel', 'scheduled');
    EXCEPTION WHEN insufficient_privilege THEN
        v_failed := true;
    END;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'Expected suspended user tournament INSERT to be blocked by RLS';
    END IF;

    -- 4. Anon can read public matches but cannot insert
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claim.role', 'anon', true);
    EXECUTE 'SET LOCAL ROLE anon';

    PERFORM id FROM public.matches WHERE id = v_match_id;

    v_failed := false;
    BEGIN
        INSERT INTO public.matches (id, organizer_id, sport_type, status, participants)
        VALUES (gen_random_uuid(), v_user_id, 'Football', 'scheduled', '[{"name":"A"},{"name":"B"}]'::jsonb);
    EXCEPTION WHEN insufficient_privilege THEN
        v_failed := true;
    END;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'Expected anon match INSERT to be blocked';
    END IF;

    RESET ROLE;
END $$;

ROLLBACK;
