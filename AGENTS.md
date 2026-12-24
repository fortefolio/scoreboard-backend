# ScoreBoard Backend — Agent Directives

See [GEMINI.md](./GEMINI.md) for full schema, RLS, and Edge Function directives.

## Pre-Commit Test Verification
- **Before committing, make sure all tests are passing** so we don't waste GHA resources on failed CI/CD.
- **If tests fail, do NOT fix them automatically.** Report the failing tests and root cause to the user and wait for their decision on what to do.

## Cross-Platform Parity (Backend → Web & Mobile)
- **Every schema, RPC, Edge Function, or notification/preference change in `scoreboard-backend` MUST be checked against both `../scoreboard-web` and `../scoreboard-mobile`** before finishing, ensuring both clients and their tests stay in sync.
