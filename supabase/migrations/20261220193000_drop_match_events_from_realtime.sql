-- ============================================================================
-- Migration: 20261220193000_drop_match_events_from_realtime.sql
-- Purpose:
--   Drop high-frequency append-only `public.match_events` from the
--   `supabase_realtime` publication. Both Web and Mobile now receive live
--   match events via Realtime `broadcast` (`score_update` / `SCORE_UPDATED`),
--   eliminating unnecessary WAL polling (`realtime.list_changes`) on Free Tier.
-- ============================================================================

DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime'
      AND schemaname = 'public'
      AND tablename = 'match_events'
  ) THEN
    ALTER PUBLICATION supabase_realtime DROP TABLE public.match_events;
  END IF;
END;
$$;
