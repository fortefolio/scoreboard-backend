-- Fix: authenticated role only has column-level SELECT on specific public.users columns
-- (not suspended_at). Direct subqueries on public.users in RESTRICTIVE RLS policies
-- on matches and tournaments threw `42501 permission denied for table users`.
-- Use a SECURITY DEFINER helper evaluated once per statement via initPlan.

CREATE OR REPLACE FUNCTION public.is_current_user_suspended()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = (SELECT auth.uid())
      AND u.suspended_at IS NOT NULL
  );
$$;

REVOKE ALL ON FUNCTION public.is_current_user_suspended() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_current_user_suspended() TO authenticated;

DROP POLICY IF EXISTS "Suspended users cannot create matches" ON public.matches;
CREATE POLICY "Suspended users cannot create matches"
  ON public.matches
  AS RESTRICTIVE
  FOR INSERT
  TO authenticated
  WITH CHECK ((SELECT NOT public.is_current_user_suspended()));

DROP POLICY IF EXISTS "Suspended users cannot update matches" ON public.matches;
CREATE POLICY "Suspended users cannot update matches"
  ON public.matches
  AS RESTRICTIVE
  FOR UPDATE
  TO authenticated
  USING ((SELECT NOT public.is_current_user_suspended()));

DROP POLICY IF EXISTS "Suspended users cannot create tournaments" ON public.tournaments;
CREATE POLICY "Suspended users cannot create tournaments"
  ON public.tournaments
  AS RESTRICTIVE
  FOR INSERT
  TO authenticated
  WITH CHECK ((SELECT NOT public.is_current_user_suspended()));

DROP POLICY IF EXISTS "Suspended users cannot update tournaments" ON public.tournaments;
CREATE POLICY "Suspended users cannot update tournaments"
  ON public.tournaments
  AS RESTRICTIVE
  FOR UPDATE
  TO authenticated
  USING ((SELECT NOT public.is_current_user_suspended()));
