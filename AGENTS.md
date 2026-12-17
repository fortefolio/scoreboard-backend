# ScoreBoard Backend — Agent Directives

See [GEMINI.md](./GEMINI.md) for full schema, RLS, and Edge Function directives.

## Cross-Platform Parity (Backend → Web & Mobile)
- **Every schema, RPC, Edge Function, or notification/preference change in `scoreboard-backend` MUST be checked against both `../scoreboard-web` and `../scoreboard-mobile`** before finishing, ensuring both clients and their tests stay in sync.
