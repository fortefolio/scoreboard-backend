-- ScoreBoard deterministic seed data for local development & Web/Mobile parity verification.
-- Loaded automatically on `supabase db reset` when [db.seed] enabled = true in config.toml.

-- 1. Seeded Auth Users (password for all seeded accounts: ParityTest123!)
INSERT INTO auth.users (
  id,
  instance_id,
  aud,
  role,
  email,
  encrypted_password,
  email_confirmed_at,
  raw_app_meta_data,
  raw_user_meta_data,
  created_at,
  updated_at,
  confirmation_token,
  email_change,
  email_change_token_new,
  recovery_token
)
VALUES
  (
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000000',
    'authenticated',
    'authenticated',
    'parity-org@scoreboard.local',
    extensions.crypt('ParityTest123!', extensions.gen_salt('bf')),
    NOW(),
    '{"provider":"email","providers":["email"]}'::jsonb,
    '{"username":"parity_org","display_name":"Parity Organizer"}'::jsonb,
    NOW(),
    NOW(),
    '',
    '',
    '',
    ''
  ),
  (
    '00000000-0000-0000-0000-000000000002',
    '00000000-0000-0000-0000-000000000000',
    'authenticated',
    'authenticated',
    'parity-umpire@scoreboard.local',
    extensions.crypt('ParityTest123!', extensions.gen_salt('bf')),
    NOW(),
    '{"provider":"email","providers":["email"]}'::jsonb,
    '{"username":"parity_umpire","display_name":"Parity Umpire"}'::jsonb,
    NOW(),
    NOW(),
    '',
    '',
    '',
    ''
  ),
  (
    '00000000-0000-0000-0000-000000000003',
    '00000000-0000-0000-0000-000000000000',
    'authenticated',
    'authenticated',
    'parity-mobile@scoreboard.local',
    extensions.crypt('ParityTest123!', extensions.gen_salt('bf')),
    NOW(),
    '{"provider":"email","providers":["email"]}'::jsonb,
    '{"username":"parity_mobile","display_name":"Parity Mobile"}'::jsonb,
    NOW(),
    NOW(),
    '',
    '',
    '',
    ''
  )
ON CONFLICT (id) DO NOTHING;

INSERT INTO auth.identities (
  id,
  user_id,
  identity_data,
  provider,
  provider_id,
  last_sign_in_at,
  created_at,
  updated_at
)
SELECT
  id,
  id,
  jsonb_build_object('sub', id::text, 'email', email),
  'email',
  id::text,
  NOW(),
  NOW(),
  NOW()
FROM auth.users
WHERE id IN (
  '00000000-0000-0000-0000-000000000001',
  '00000000-0000-0000-0000-000000000002',
  '00000000-0000-0000-0000-000000000003'
)
ON CONFLICT DO NOTHING;

-- Upgrade organizer and isolated mobile test accounts to Pro
UPDATE public.users
SET subscription_tier = 'pro'
WHERE id IN (
  '00000000-0000-0000-0000-000000000001',
  '00000000-0000-0000-0000-000000000003'
);

-- 2. Seeded Public Tournament (fixed UUID for deep-link parity checks)
INSERT INTO public.tournaments (
  id,
  organizer_id,
  name,
  sport_type,
  status,
  visibility,
  start_date,
  end_date,
  settings
)
VALUES (
  '20000000-0000-0000-0000-000000000001',
  '00000000-0000-0000-0000-000000000001',
  'Parity Open 2026',
  'Tennis',
  'pending',
  'public',
  NOW() + INTERVAL '1 day',
  NOW() + INTERVAL '3 days',
  '{"max_teams": 16, "number_of_courts": 4, "stage_1": {"type": "bracket"}}'::jsonb
)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.tournament_participants (
  id,
  tournament_id,
  name,
  contact_email,
  seed,
  confirmation_status
)
SELECT * FROM (VALUES
  (
    '30000000-0000-0000-0000-000000000001'::uuid,
    '20000000-0000-0000-0000-000000000001'::uuid,
    'Lisbon Aces',
    'aces@scoreboard.local',
    1,
    'confirmed'
  ),
  (
    '30000000-0000-0000-0000-000000000002'::uuid,
    '20000000-0000-0000-0000-000000000001'::uuid,
    'Porto Smash',
    'smash@scoreboard.local',
    2,
    'confirmed'
  )
) AS v(id, tournament_id, name, contact_email, seed, confirmation_status)
WHERE NOT EXISTS (
  SELECT 1 FROM public.tournament_participants tp WHERE tp.id = v.id
);

-- 3. Seeded Read-Only Parity Matches across core sports
INSERT INTO public.matches (
  id,
  organizer_id,
  umpire_id,
  umpire_invite_status,
  sport_type,
  participants,
  status,
  scores,
  settings,
  scheduled_at
)
VALUES
  (
    '10000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000002',
    'accepted',
    'Tennis',
    '[{"name": "Carlos Alcaraz"}, {"name": "Jannik Sinner"}]'::jsonb,
    'ongoing',
    '{
      "current": {"home": 1, "away": 0},
      "serving_index": 0,
      "tennis": {
        "sets": [{"home": 6, "away": 4}],
        "games": [2, 1],
        "points": [2, 1]
      }
    }'::jsonb,
    '{"max_sets": 3}'::jsonb,
    NOW()
  ),
  (
    '10000000-0000-0000-0000-000000000002',
    '00000000-0000-0000-0000-000000000001',
    NULL,
    'pending',
    'Basketball',
    '[{"name": "Lisbon Lions"}, {"name": "Porto Tigers"}]'::jsonb,
    'ongoing',
    '{
      "current": {"home": 72, "away": 68},
      "basketball": {
        "period": 4,
        "quarters": [
          {"home": 20, "away": 18},
          {"home": 18, "away": 17},
          {"home": 19, "away": 18},
          {"home": 15, "away": 15}
        ],
        "fouls": {"home": 3, "away": 2},
        "timeouts": {"home": 2, "away": 1}
      }
    }'::jsonb,
    '{"quarter_minutes": 10}'::jsonb,
    NOW()
  ),
  (
    '10000000-0000-0000-0000-000000000003',
    '00000000-0000-0000-0000-000000000001',
    NULL,
    'pending',
    'Football',
    '[{"name": "FC Benfica"}, {"name": "Sporting CP"}]'::jsonb,
    'ongoing',
    '{
      "current": {"home": 2, "away": 1},
      "football": {
        "period": "2nd Half",
        "yellow_cards": {"home": 1, "away": 2},
        "red_cards": {"home": 0, "away": 0},
        "corners": {"home": 4, "away": 3}
      }
    }'::jsonb,
    '{"half_minutes": 45}'::jsonb,
    NOW()
  ),
  (
    '10000000-0000-0000-0000-000000000004',
    '00000000-0000-0000-0000-000000000001',
    NULL,
    'pending',
    'Volleyball',
    '[{"name": "Porto Volley"}, {"name": "Braga Spikers"}]'::jsonb,
    'completed',
    '{
      "current": {"home": 3, "away": 1},
      "volleyball": {
        "sets": [
          {"home": 25, "away": 21},
          {"home": 22, "away": 25},
          {"home": 25, "away": 19},
          {"home": 25, "away": 20}
        ]
      }
    }'::jsonb,
    '{"max_sets": 5}'::jsonb,
    NOW() - INTERVAL '2 hours'
  ),
  (
    '10000000-0000-0000-0000-000000000005',
    '00000000-0000-0000-0000-000000000001',
    NULL,
    'pending',
    'Padel',
    '[{"name": "Coello / Tapia"}, {"name": "Galan / Chingotto"}]'::jsonb,
    'ongoing',
    '{
      "current": {"home": 1, "away": 1},
      "serving_index": 1,
      "tennis": {
        "sets": [{"home": 6, "away": 3}, {"home": 4, "away": 6}],
        "games": [3, 2],
        "points": [2, 2]
      }
    }'::jsonb,
    '{"max_sets": 3, "no_ad": true}'::jsonb,
    NOW()
  ),
  (
    '10000000-0000-0000-0000-000000000006',
    '00000000-0000-0000-0000-000000000001',
    NULL,
    'pending',
    'Beach Volleyball',
    '[{"name": "Ahman / Hellvig"}, {"name": "Mol / Sorum"}]'::jsonb,
    'ongoing',
    '{
      "current": {"home": 1, "away": 0},
      "serving_index": 0,
      "volleyball": {
        "sets": [{"home": 21, "away": 18}],
        "points": [12, 10]
      }
    }'::jsonb,
    '{"max_sets": 3}'::jsonb,
    NOW()
  ),
  (
    '10000000-0000-0000-0000-000000000007',
    '00000000-0000-0000-0000-000000000001',
    NULL,
    'pending',
    'Volleyball',
    '[{"name": "SL Benfica"}, {"name": "Sporting CP"}]'::jsonb,
    'ongoing',
    '{
      "current": {"home": 2, "away": 1},
      "serving_index": 0,
      "volleyball": {
        "sets": [
          {"home": 25, "away": 21},
          {"home": 22, "away": 25},
          {"home": 25, "away": 19}
        ],
        "points": [14, 11]
      }
    }'::jsonb,
    '{"max_sets": 5}'::jsonb,
    NOW()
  ),
  (
    '10000000-0000-0000-0000-000000000009',
    '00000000-0000-0000-0000-000000000003',
    '00000000-0000-0000-0000-000000000001',
    'accepted',
    'Tennis',
    '[{"name": "Casper Ruud"}, {"name": "Stefanos Tsitsipas"}]'::jsonb,
    'scheduled',
    '{"current": {"home": 0, "away": 0}}'::jsonb,
    '{"max_sets": 3}'::jsonb,
    NOW() + INTERVAL '4 hours'
  )
ON CONFLICT (id) DO UPDATE
SET status = EXCLUDED.status,
    scores = EXCLUDED.scores;

-- 4. Seeded Ongoing Bracketed Tournament + Bracket Match + Notification
INSERT INTO public.tournaments (
  id,
  organizer_id,
  name,
  sport_type,
  status,
  visibility,
  start_date,
  end_date,
  settings
)
VALUES (
  '20000000-0000-0000-0000-000000000002',
  '00000000-0000-0000-0000-000000000001',
  'Parity Masters Bracket',
  'Tennis',
  'ongoing',
  'public',
  NOW() - INTERVAL '1 day',
  NOW() + INTERVAL '2 days',
  '{"max_teams": 4, "number_of_courts": 2, "stage_1": {"type": "bracket"}}'::jsonb
)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.matches (
  id,
  organizer_id,
  tournament_id,
  sport_type,
  participants,
  status,
  scores,
  settings,
  scheduled_at
)
VALUES (
  '10000000-0000-0000-0000-000000000008',
  '00000000-0000-0000-0000-000000000001',
  '20000000-0000-0000-0000-000000000002',
  'Tennis',
  '[{"name": "Lisbon Aces"}, {"name": "Porto Smash"}]'::jsonb,
  'ongoing',
  '{"current": {"home": 1, "away": 0}, "tennis": {"sets": [{"home": 6, "away": 3}], "games": [1, 0], "points": [1, 0]}}'::jsonb,
  '{"max_sets": 3}'::jsonb,
  NOW()
)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.bracket_matches (
  id,
  tournament_id,
  match_id,
  round_number
)
VALUES (
  '50000000-0000-0000-0000-000000000001',
  '20000000-0000-0000-0000-000000000002',
  '10000000-0000-0000-0000-000000000008',
  1
)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.notifications (
  id,
  user_id,
  title,
  body,
  data
)
VALUES (
  '60000000-0000-0000-0000-000000000001',
  '00000000-0000-0000-0000-000000000001',
  'Umpire Appointment Accepted',
  'You were assigned as umpire for Casper Ruud vs Stefanos Tsitsipas.',
  '{"match_id": "10000000-0000-0000-0000-000000000009", "type": "umpire_assigned"}'::jsonb
)
ON CONFLICT (id) DO NOTHING;
