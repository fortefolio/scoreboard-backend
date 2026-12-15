-- 1. Create Supabase Storage bucket for custom OBS overlay club/sponsor logos
--    Capped at 512 KB, PNG/WebP/JPEG only (no SVG to prevent script injection).
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'overlay-assets',
  'overlay-assets',
  true,
  524288,
  ARRAY['image/png', 'image/webp', 'image/jpeg']
)
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "Public read overlay assets" ON storage.objects;
CREATE POLICY "Public read overlay assets"
  ON storage.objects FOR SELECT
  USING (bucket_id = 'overlay-assets');

DROP POLICY IF EXISTS "Users upload own overlay assets" ON storage.objects;
CREATE POLICY "Users upload own overlay assets"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'overlay-assets'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

DROP POLICY IF EXISTS "Users update own overlay assets" ON storage.objects;
CREATE POLICY "Users update own overlay assets"
  ON storage.objects FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'overlay-assets'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

DROP POLICY IF EXISTS "Users delete own overlay assets" ON storage.objects;
CREATE POLICY "Users delete own overlay assets"
  ON storage.objects FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'overlay-assets'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

-- 2. Add additive location_city / location_country columns for Geo Discovery
ALTER TABLE public.tournaments
  ADD COLUMN IF NOT EXISTS location_city TEXT,
  ADD COLUMN IF NOT EXISTS location_country TEXT;

ALTER TABLE public.matches
  ADD COLUMN IF NOT EXISTS location_city TEXT,
  ADD COLUMN IF NOT EXISTS location_country TEXT;

CREATE INDEX IF NOT EXISTS idx_tournaments_location
  ON public.tournaments(location_country, location_city)
  WHERE location_city IS NOT NULL OR location_country IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_matches_location
  ON public.matches(location_country, location_city)
  WHERE location_city IS NOT NULL OR location_country IS NOT NULL;
