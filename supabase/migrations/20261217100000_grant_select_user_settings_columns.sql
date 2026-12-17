-- Grant SELECT on display_name and preferences to authenticated users so Settings
-- (mobile and web) can load username, display_name, subscription_tier, and preferences.
-- Note: email remains excluded from SELECT to preserve OWASP PII protection.
GRANT SELECT (display_name, preferences) ON public.users TO authenticated;
