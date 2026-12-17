-- Include public display_name in search_umpires RPC results and search filter
DROP FUNCTION IF EXISTS public.search_umpires(TEXT);

CREATE OR REPLACE FUNCTION public.search_umpires(p_query TEXT)
RETURNS TABLE (
  id UUID,
  username TEXT,
  display_name TEXT
) AS $$
DECLARE
  v_escaped TEXT;
BEGIN
  IF length(trim(coalesce(p_query, ''))) < 3 THEN
    RETURN;
  END IF;

  v_escaped := replace(replace(replace(trim(p_query), '\', '\\'), '%', '\%'), '_', '\_');

  RETURN QUERY
  SELECT u.id, u.username, u.display_name
  FROM public.users u
  WHERE u.deleted_at IS NULL
    AND (
      u.username ILIKE '%' || v_escaped || '%'
      OR u.display_name ILIKE '%' || v_escaped || '%'
      OR u.email ILIKE v_escaped || '%'
    )
  LIMIT 10;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.search_umpires(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_umpires(TEXT) TO authenticated;
