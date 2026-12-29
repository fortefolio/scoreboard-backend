-- Minimal user-blocking table for Apple App Store Guideline 1.2 (UGC safety).
-- Users can block/unblock other users and filter their content client-side.
CREATE TABLE IF NOT EXISTS public.blocked_users (
  blocker_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  blocked_id UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (blocker_id, blocked_id),
  CONSTRAINT blocked_users_no_self_block CHECK (blocker_id <> blocked_id)
);

CREATE INDEX IF NOT EXISTS idx_blocked_users_blocker_id
  ON public.blocked_users (blocker_id);

ALTER TABLE public.blocked_users ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own blocks" ON public.blocked_users;
CREATE POLICY "Users can view their own blocks"
  ON public.blocked_users
  FOR SELECT
  TO authenticated
  USING (blocker_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can create their own blocks" ON public.blocked_users;
CREATE POLICY "Users can create their own blocks"
  ON public.blocked_users
  FOR INSERT
  TO authenticated
  WITH CHECK (blocker_id = (SELECT auth.uid()) AND blocked_id <> (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can delete their own blocks" ON public.blocked_users;
CREATE POLICY "Users can delete their own blocks"
  ON public.blocked_users
  FOR DELETE
  TO authenticated
  USING (blocker_id = (SELECT auth.uid()));

REVOKE ALL ON TABLE public.blocked_users FROM PUBLIC, anon;
GRANT SELECT, INSERT, DELETE ON TABLE public.blocked_users TO authenticated;
