-- Ensure pg_net is enabled so notification & signup webhook triggers fire
-- automatically after fresh local starts and db resets (safe no-op on prod).
-- Guarded so plain Postgres CI environments without pg_net don't fail.
DO $$
BEGIN
  CREATE EXTENSION IF NOT EXISTS pg_net;
EXCEPTION
  WHEN undefined_file OR feature_not_supported THEN
    RAISE NOTICE 'pg_net extension not available in this environment, skipping.';
END $$;
