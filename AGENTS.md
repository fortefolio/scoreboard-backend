# ScoreBoard Backend — Agent Directives

See [GEMINI.md](./GEMINI.md) for full schema, RLS, and Edge Function directives.

## Pre-Commit Test Verification
- **Before committing, make sure all tests are passing** so we don't waste GHA resources on failed CI/CD:
  - Run the exact GHA SQL check against a disposable `postgres:15-alpine` container: apply `tests/sql/00_shims.sql`, all `supabase/migrations/*.sql` in order with `-v ON_ERROR_STOP=1`, then `tests/sql/01_verify_triggers.sql` and `tests/sql/02_verify_rls_grants.sql`.
- **If tests fail, do NOT fix them automatically.** Report the failing tests and root cause to the user and wait for their decision on what to do.

## Cross-Platform Parity (Backend → Web & Mobile)
- **Every schema, RPC, Edge Function, or notification/preference change in `scoreboard-backend` MUST be checked against both `../scoreboard-web` and `../scoreboard-mobile`** before finishing, ensuring both clients and their tests stay in sync.
