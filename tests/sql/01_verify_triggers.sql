-- Verifies critical DB triggers & RPC contracts:
--   1. handle_umpire_invitation skips self-assigned organizer on INSERT
--   2. handle_match_score_update_notification ignores clock-only updates
--   3. handle_match_score_update_notification creates milestone rows vs live-collapse rows
--   4. NULL -> 0-0 score initialization does not create a false score_update notification
--   5. Football card notifications use only the booked team name
--   6. Following a user (entity_type = 'user') notifies on organizer matches

DO $$
DECLARE
    v_org_id UUID := gen_random_uuid();
    v_follower_id UUID := gen_random_uuid();
    v_user_follower_id UUID := gen_random_uuid();
    v_fb_match_id UUID := gen_random_uuid();
    v_bb_match_id UUID := gen_random_uuid();
    v_null_init_match_id UUID := gen_random_uuid();
    v_self_invite_count INT;
    v_clock_notif_count INT;
    v_goal_notif_count INT;
    v_bb_notif_count INT;
    v_bb_collapse_key TEXT;
    v_null_init_count INT;
    v_card_title TEXT;
    v_user_follow_notif_count INT;
BEGIN
    INSERT INTO auth.users (id, email) VALUES
        (v_org_id, 'org@test.local'),
        (v_follower_id, 'follower@test.local'),
        (v_user_follower_id, 'user_follower@test.local');

    INSERT INTO public.users (id, email, username, subscription_tier) VALUES
        (v_org_id, 'org@test.local', 'org_ci', 'pro'),
        (v_follower_id, 'follower@test.local', 'follower_ci', 'free'),
        (v_user_follower_id, 'user_follower@test.local', 'user_follower_ci', 'free')
    ON CONFLICT (id) DO NOTHING;

    -- 1. Creating a match with umpire_id = organizer_id must NOT notify organizer
    INSERT INTO public.matches (id, organizer_id, umpire_id, sport_type, status, participants, scores)
    VALUES (
        v_fb_match_id,
        v_org_id,
        v_org_id,
        'Football',
        'ongoing',
        '[{"name":"AAC"},{"name":"AAV"}]'::jsonb,
        '{"current":{"home":0,"away":0},"football":{"goals":{"home":0,"away":0},"is_clock_running":false,"elapsed_seconds":0}}'::jsonb
    );

    SELECT COUNT(*) INTO v_self_invite_count
    FROM public.notifications
    WHERE user_id = v_org_id AND (data->>'type') = 'umpire_invitation';

    IF v_self_invite_count <> 0 THEN
        RAISE EXCEPTION 'Expected 0 self-invite notifications, got %', v_self_invite_count;
    END IF;

    -- Follower follows the football match
    INSERT INTO public.follows (user_id, entity_type, entity_id)
    VALUES (v_follower_id, 'match', v_fb_match_id);

    -- 2. Clock-only update must NOT create a notification
    UPDATE public.matches
    SET scores = '{"current":{"home":0,"away":0},"football":{"goals":{"home":0,"away":0},"is_clock_running":true,"elapsed_seconds":12}}'::jsonb
    WHERE id = v_fb_match_id;

    SELECT COUNT(*) INTO v_clock_notif_count
    FROM public.notifications
    WHERE user_id = v_follower_id AND (data->>'match_id') = v_fb_match_id::text;

    IF v_clock_notif_count <> 0 THEN
        RAISE EXCEPTION 'Expected 0 clock-toggle notifications, got %', v_clock_notif_count;
    END IF;

    -- 3. Football goal creates a milestone notification
    UPDATE public.matches
    SET scores = '{"current":{"home":1,"away":0},"football":{"goals":{"home":1,"away":0},"is_clock_running":true,"elapsed_seconds":65}}'::jsonb
    WHERE id = v_fb_match_id;

    SELECT COUNT(*) INTO v_goal_notif_count
    FROM public.notifications
    WHERE user_id = v_follower_id AND (data->>'match_id') = v_fb_match_id::text;

    IF v_goal_notif_count <> 1 THEN
        RAISE EXCEPTION 'Expected 1 goal notification, got %', v_goal_notif_count;
    END IF;

    -- 4. Basketball live updates collapse into 1 row with collapse_key
    INSERT INTO public.matches (id, organizer_id, umpire_id, sport_type, status, participants, scores)
    VALUES (
        v_bb_match_id,
        v_org_id,
        v_org_id,
        'Basketball',
        'ongoing',
        '[{"name":"Lakers"},{"name":"Warriors"}]'::jsonb,
        '{"current":{"home":0,"away":0},"basketball":{"period":"Q1"}}'::jsonb
    );

    INSERT INTO public.follows (user_id, entity_type, entity_id)
    VALUES (v_follower_id, 'match', v_bb_match_id);

    UPDATE public.matches
    SET scores = '{"current":{"home":2,"away":0},"basketball":{"period":"Q1"}}'::jsonb
    WHERE id = v_bb_match_id;

    UPDATE public.matches
    SET scores = '{"current":{"home":5,"away":0},"basketball":{"period":"Q1"}}'::jsonb
    WHERE id = v_bb_match_id;

    SELECT COUNT(*), MAX(data->>'collapse_key')
    INTO v_bb_notif_count, v_bb_collapse_key
    FROM public.notifications
    WHERE user_id = v_follower_id AND (data->>'match_id') = v_bb_match_id::text;

    IF v_bb_notif_count <> 1 THEN
        RAISE EXCEPTION 'Expected 1 collapsed basketball notification, got %', v_bb_notif_count;
    END IF;

    IF v_bb_collapse_key IS DISTINCT FROM ('match_' || v_bb_match_id::text) THEN
        RAISE EXCEPTION 'Unexpected collapse_key: %', v_bb_collapse_key;
    END IF;

    -- 5 & 6. User follow + NULL -> 0-0 init suppression + single-team card title
    INSERT INTO public.follows (user_id, entity_type, entity_id)
    VALUES (v_user_follower_id, 'user', v_org_id);

    INSERT INTO public.matches (id, organizer_id, umpire_id, sport_type, status, participants, scores)
    VALUES (
        v_null_init_match_id,
        v_org_id,
        v_org_id,
        'Football',
        'ongoing',
        '[{"name":"Benfica"},{"name":"Famalicão"}]'::jsonb,
        NULL
    );

    -- Initializing NULL scores to 0-0 / 0 cards must NOT trigger a notification
    UPDATE public.matches
    SET scores = '{"current":{"home":0,"away":0},"football":{"goals":[0,0],"period":"1ª Parte","elapsed_seconds":0,"is_clock_running":true,"yellow_cards":{"home":0,"away":0},"red_cards":{"home":0,"away":0}}}'::jsonb
    WHERE id = v_null_init_match_id;

    SELECT COUNT(*) INTO v_null_init_count
    FROM public.notifications
    WHERE user_id = v_user_follower_id AND (data->>'match_id') = v_null_init_match_id::text;

    IF v_null_init_count <> 0 THEN
        RAISE EXCEPTION 'Expected 0 notifications on NULL->0-0 init, got %', v_null_init_count;
    END IF;

    -- Away yellow card must notify user-follower with only the booked team name
    UPDATE public.matches
    SET scores = '{"current":{"home":0,"away":0},"football":{"goals":[0,0],"period":"1ª Parte","elapsed_seconds":120,"is_clock_running":true,"yellow_cards":{"home":0,"away":1},"red_cards":{"home":0,"away":0}}}'::jsonb
    WHERE id = v_null_init_match_id;

    SELECT COUNT(*), MAX(title || '|' || body)
    INTO v_user_follow_notif_count, v_card_title
    FROM public.notifications
    WHERE user_id = v_user_follower_id AND (data->>'match_id') = v_null_init_match_id::text;

    IF v_user_follow_notif_count <> 1 THEN
        RAISE EXCEPTION 'Expected 1 user-follow card notification, got %', v_user_follow_notif_count;
    END IF;

    IF v_card_title NOT LIKE 'Benfica - Famalicão|%Yellow Card · Famalicão%' THEN
        RAISE EXCEPTION 'Expected Benfica - Famalicão with Yellow Card · Famalicão, got %', v_card_title;
    END IF;

    -- 7. Football period_change event preserves string period ('2ª Parte') instead of resetting to 1
    INSERT INTO public.match_events (match_id, event_data)
    VALUES (
        v_null_init_match_id,
        '{"type":"period_change","period":"2ª Parte","elapsed_seconds":2700}'::jsonb
    );

    IF (
        SELECT scores->'football'->>'period'
        FROM public.matches
        WHERE id = v_null_init_match_id
    ) IS DISTINCT FROM '2ª Parte' THEN
        RAISE EXCEPTION 'Expected period_change to preserve 2ª Parte';
    END IF;
END $$;
