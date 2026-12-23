-- Ensure pg_net is enabled so notification & signup webhook triggers fire
-- automatically after fresh local starts and db resets (safe no-op on prod).
CREATE EXTENSION IF NOT EXISTS pg_net;
