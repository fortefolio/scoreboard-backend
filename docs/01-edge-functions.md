# Backend Services & Edge Functions

ScoreBoard backend services run on Supabase (PostgreSQL 15, Deno Edge Functions, and Realtime WebSockets).

---

## 1. Stripe Subscription Lifecycle

```mermaid
sequenceDiagram
    autonumber
    actor User as User (Web)
    participant Edge as Edge Function (create-checkout-session)
    participant Stripe as Stripe Checkout
    participant Webhook as Edge Function (stripe-webhook)
    participant DB as Supabase PostgreSQL

    User->>Edge: Request checkout session (plan: 'monthly' | 'annual')
    Edge->>Stripe: Create Checkout Session with client_reference_id = user_id
    Stripe-->>User: Redirect to Stripe hosted checkout
    User->>Stripe: Completes payment
    Stripe->>Webhook: Event: checkout.session.completed
    Webhook->>DB: Upsert subscriptions record (status='active')
    Webhook->>DB: Update users.subscription_tier = 'pro'
    Webhook-->>Stripe: 200 OK
```

---

## 2. Edge Function Catalog

All functions are located under [`scoreboard-backend/supabase/functions/`](file:///Users/goncaloforte/Sandbox/ScoreBoard/scoreboard-backend/supabase/functions/):

### `stripe-webhook`
Handles asynchronous payment lifecycle webhooks from Stripe:
- **`checkout.session.completed`**: Creates an active record in `subscriptions` and sets `users.subscription_tier = 'pro'`.
- **`customer.subscription.updated`**: Syncs status transitions (`active`, `past_due`, `canceled`) and renewal dates.
- **`customer.subscription.deleted`**: Downgrades `users.subscription_tier = 'free'` and marks the subscription as `canceled`.
- **`invoice.payment_succeeded`** / **`invoice.payment_failed`**: Updates billing health and logs renewal confirmations.

### `create-checkout-session`
- Receives: `{ priceId?: string, planType: 'monthly' | 'annual', currency?: 'eur' | 'usd' }`.
- Injects user ID into `client_reference_id` and metadata.
- Returns: `{ url: string }` redirecting the client to Stripe Checkout.

### `create-portal-session`
- Authenticates the current user session.
- Retrieves or generates the Stripe Customer ID.
- Returns: `{ url: string }` directing the user to the self-service Stripe Customer Portal.

### `fcm-notifications`
- Dispatches push notifications to iOS (APNs HTTP/2) and Android (FCM HTTP v1) devices when unread notifications are inserted or updated in `public.notifications`, and prunes invalid tokens from `user_tokens`.

### `delete-account`
- Authenticated GDPR Article 17 endpoint. Runs active-tournament/match preflight checks, cancels active Stripe subscriptions, revokes Apple tokens (when configured/provided), and executes `delete_user_account()`.

### `generate-tournament-bracket` & `advance-to-knockout`
- Organizer-only endpoints that generate single-elimination, double-elimination, or group-stage fixtures (`matches`) and advance group winners to knockout rounds using `group_standings`.

### `finalize-match`
- Organizer or accepted-umpire endpoint that validates match completion rules across all 6 supported sports, atomically marks the match `completed`, and advances winners/losers in brackets via `set_match_participant_slot`.

### `tournament-signup` & `send-signup-email`
- `tournament-signup` (`verify_jwt = false`): Public endpoint with Cloudflare Turnstile verification, IP/email rate limiting, and double-opt-in confirmation emails via Resend.
- `send-signup-email`: Internal `pg_net` webhook triggered once a participant's `confirmation_status` is `confirmed`.

### `revenuecat-webhook`
- Validates `REVENUECAT_WEBHOOK_SECRET` and syncs Apple App Store / Google Play subscription lifecycle events (`INITIAL_PURCHASE`, `RENEWAL`, `CANCELLATION`, `EXPIRATION`, etc.) into `subscriptions` and `users.subscription_tier`.

### `generate-mexicano-round`
- Organizer-only endpoint that pairs Padel Mexicano players dynamically based on current individual standings after each completed round.

### `report-content`
- Authenticated user endpoint that records abuse/spam reports into `public.content_reports`.

---

## 3. Realtime WebSockets

ScoreBoard broadcasts live game updates through Supabase Realtime:
- **Channel**: `broadcast_overlay_{matchId}` / `match-{matchId}`
- **Events**: `postgres_changes` on the `matches` table (filtered by `id = matchId`).
- **Consumers**: Web Match Details, Scoreboard Umpire screen, Mobile Spectator screen, and OBS Broadcast Overlays.
