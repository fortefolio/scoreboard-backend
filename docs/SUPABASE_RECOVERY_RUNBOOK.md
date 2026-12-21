# Supabase Production Recovery Runbook (`olidavpunnwkhbxihvue`)

## 1. Triage by Dashboard Health Indicators

Open **Supabase Dashboard → Project Overview → Status** and **Observability → Overview**:

### Case A: Database is Healthy (`CPU < 50%`, `RAM < 80%`, `conns < 50/60`), but **Auth / PostgREST / Storage** are Unhealthy
*Symptom: Browser shows `token?grant_type=refresh_token (pending)` or 5xx/timeouts while Postgres itself is idle.*

1. Check **[status.supabase.com](https://status.supabase.com)** for `eu-west-2` (London) / Auth / API Gateway incidents.
2. If no platform-wide incident is listed, go to **Project Settings → General → Restart project** (restarts Auth/GoTrue, PostgREST, and Storage containers without data loss).
3. Wait **2–5 minutes** for all service health checks to turn green, then test `https://skorbrd.com`.

### Case B: Database is Unhealthy (`CPU > 90%`, `RAM > 90%`, `conns near 60/60`, or `Disk IO Balance` depleted)
*Symptom: Queries time out across all endpoints, Realtime errors spike.*

1. Go to **Observability → Query Performance** and **Database Connections** to identify runaway queries or connection leaks.
2. Check **Realtime** and **Edge Functions** logs for retry storms or `WORKER_RESOURCE_LIMIT` (546).
3. Run **Project Settings → General → Fast database reboot** (or **Restart project**).
4. If Disk IO Balance on Free/Nano hit 0%, wait for burst credits to replenish or upgrade compute size.

### Case C: Edge Function `546 WORKER_RESOURCE_LIMIT` (e.g., `admin-api`)
1. Check **Edge Functions → Logs** for the failing function.
2. Redeploy without heavy external ESM bundles (e.g. `supabase functions deploy admin-api --remote=olidavpunnwkhbxihvue --no-verify-jwt`).

### Case D: `42501 permission denied for table users` on Match/Tournament writes
1. Do **not** run `GRANT SELECT ON public.users TO authenticated;` (this would expose sensitive user columns).
2. Push pending migrations from `scoreboard-backend`:
   ```bash
   supabase db push
   ```
3. Ensure any RLS policy checking restricted `public.users` columns (like `suspended_at`) uses a `SECURITY DEFINER` helper function.
