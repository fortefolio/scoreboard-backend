-- Add 'abandoned' to match_status enum in its own migration so subsequent
-- migrations can reference the committed enum value safely.
ALTER TYPE public.match_status ADD VALUE IF NOT EXISTS 'abandoned';
