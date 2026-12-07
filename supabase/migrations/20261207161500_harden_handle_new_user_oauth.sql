-- Harden handle_new_user() for Google & Apple OAuth signups:
-- 1. Preserves SET search_path = '' (ASVS V1.2.4).
-- 2. Sanitizes username and resolves collisions automatically so OAuth signups
--    with duplicate display names or Apple Private Relay emails never fail.

CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_raw_username TEXT;
  v_base_username TEXT;
  v_candidate TEXT;
  v_display_name TEXT;
  v_attempt INT := 0;
BEGIN
  v_raw_username := COALESCE(
    NULLIF(trim(new.raw_user_meta_data->>'username'), ''),
    NULLIF(trim(new.raw_user_meta_data->>'display_name'), ''),
    NULLIF(trim(new.raw_user_meta_data->>'full_name'), ''),
    NULLIF(trim(new.raw_user_meta_data->>'name'), ''),
    CASE
      WHEN new.email IS NOT NULL AND new.email NOT ILIKE '%@privaterelay.appleid.com'
        THEN NULLIF(split_part(new.email, '@', 1), '')
      ELSE NULL
    END,
    'player'
  );

  v_base_username := regexp_replace(lower(v_raw_username), '[^a-z0-9_]+', '_', 'g');
  v_base_username := trim(both '_' from v_base_username);
  IF v_base_username IS NULL OR length(v_base_username) = 0 THEN
    v_base_username := 'player';
  END IF;
  v_base_username := left(v_base_username, 20);

  v_display_name := COALESCE(
    NULLIF(trim(new.raw_user_meta_data->>'display_name'), ''),
    NULLIF(trim(new.raw_user_meta_data->>'full_name'), ''),
    NULLIF(trim(new.raw_user_meta_data->>'name'), ''),
    CASE
      WHEN new.email IS NOT NULL AND new.email NOT ILIKE '%@privaterelay.appleid.com'
        THEN NULLIF(split_part(new.email, '@', 1), '')
      ELSE NULL
    END,
    'Player'
  );

  v_candidate := v_base_username;

  LOOP
    BEGIN
      INSERT INTO public.users (id, subscription_tier, email, username, display_name, preferences)
      VALUES (
        new.id,
        'free',
        new.email,
        v_candidate,
        v_display_name,
        '{"language": "en", "default_sport": null, "haptics_enabled": true, "sound_enabled": true}'::jsonb
      );
      EXIT;
    EXCEPTION
      WHEN unique_violation THEN
        v_attempt := v_attempt + 1;
        IF v_attempt > 5 THEN
          v_candidate := 'player_' || substr(replace(new.id::text, '-', ''), 1, 12);
        ELSE
          v_candidate := left(v_base_username, 18) || '_' || substr(md5(new.id::text || ':' || v_attempt::text), 1, 5);
        END IF;
    END;
  END LOOP;

  RETURN new;
END;
$$;
