-- Bound push token / Web Push subscription JSON length to prevent oversized payload abuse.
-- Added NOT VALID so existing rows do not block migration deployment.
ALTER TABLE public.user_tokens
  DROP CONSTRAINT IF EXISTS user_tokens_fcm_token_max_len;

ALTER TABLE public.user_tokens
  ADD CONSTRAINT user_tokens_fcm_token_max_len
  CHECK (length(fcm_token) <= 4096) NOT VALID;
