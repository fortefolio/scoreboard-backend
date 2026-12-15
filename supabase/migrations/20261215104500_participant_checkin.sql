-- Add venue check-in tracking to tournament_participants and expose it in
-- column-level grants and get_tournament_participants_admin().

ALTER TABLE public.tournament_participants
  ADD COLUMN IF NOT EXISTS checked_in BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE public.tournament_participants
  ADD COLUMN IF NOT EXISTS checked_in_at TIMESTAMPTZ;

GRANT SELECT (id, tournament_id, name, seed, checked_in, checked_in_at, created_at)
  ON public.tournament_participants TO anon, authenticated;

DROP FUNCTION IF EXISTS public.get_tournament_participants_admin(UUID);

CREATE OR REPLACE FUNCTION public.get_tournament_participants_admin(p_tournament_id UUID)
RETURNS TABLE (
    id UUID,
    tournament_id UUID,
    name TEXT,
    contact_email TEXT,
    form_responses JSONB,
    seed INT,
    checked_in BOOLEAN,
    checked_in_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ
) AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM public.tournaments t
        WHERE t.id = p_tournament_id
        AND t.organizer_id = (SELECT auth.uid())
    ) THEN
        RAISE EXCEPTION 'Not authorized to view participant details for this tournament';
    END IF;

    RETURN QUERY
    SELECT
        tp.id,
        tp.tournament_id,
        tp.name,
        tp.contact_email,
        tp.form_responses,
        tp.seed,
        tp.checked_in,
        tp.checked_in_at,
        tp.created_at
    FROM public.tournament_participants tp
    WHERE tp.tournament_id = p_tournament_id
    ORDER BY COALESCE(tp.seed, 2147483647) ASC, tp.created_at ASC;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

GRANT EXECUTE ON FUNCTION public.get_tournament_participants_admin(UUID) TO authenticated;
