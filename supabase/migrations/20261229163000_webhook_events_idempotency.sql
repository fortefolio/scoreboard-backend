-- Prevent duplicate processing of already-succeeded webhook events (Stripe / RevenueCat).
-- Partial index allows failed events to be logged and retried until processed.
CREATE UNIQUE INDEX IF NOT EXISTS idx_webhook_events_processed_unique
  ON public.webhook_events (provider, event_id)
  WHERE status = 'processed' AND event_id IS NOT NULL;
