-- Create saved_teams table for reusable club/team profiles and rosters.
-- Stores owner-scoped team name, optional sport_type, and JSONB players array
-- matching the existing RosterPlayer format ({ name, number?, position?, role? }).

CREATE TABLE IF NOT EXISTS public.saved_teams (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
    name TEXT NOT NULL CHECK (char_length(trim(name)) BETWEEN 1 AND 80),
    sport_type TEXT,
    players JSONB NOT NULL DEFAULT '[]'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_saved_teams_owner_updated
    ON public.saved_teams(owner_id, updated_at DESC);

ALTER TABLE public.saved_teams ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own saved teams" ON public.saved_teams;
CREATE POLICY "Users can view own saved teams"
    ON public.saved_teams FOR SELECT
    TO authenticated
    USING (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can insert own saved teams" ON public.saved_teams;
CREATE POLICY "Users can insert own saved teams"
    ON public.saved_teams FOR INSERT
    TO authenticated
    WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can update own saved teams" ON public.saved_teams;
CREATE POLICY "Users can update own saved teams"
    ON public.saved_teams FOR UPDATE
    TO authenticated
    USING (owner_id = (SELECT auth.uid()))
    WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can delete own saved teams" ON public.saved_teams;
CREATE POLICY "Users can delete own saved teams"
    ON public.saved_teams FOR DELETE
    TO authenticated
    USING (owner_id = (SELECT auth.uid()));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.saved_teams TO authenticated;
