# Pre-launch security checklist (RegMyTourna)

Aligned with the Vibe Coders pre-launch guide. Stack: **Next.js, Supabase, Vercel**.

## Platform (Supabase dashboard)

- [ ] **Leaked password protection** — Auth → Settings → enable Have I Been Pwned checks.
- [ ] **MFA** for org owners and anyone with super-admin `app_metadata.role`.
- [ ] **Rotate service role key** after any incident; never use `NEXT_PUBLIC_*` for secrets.
- [ ] **Review Auth audit logs** periodically (signups, recovery, odd user agents).
- [ ] After any migration that `CREATE OR REPLACE` a `SECURITY DEFINER` function, re-run grant lockdown (see `20261220120000_security_lockdown_rpc_grants.sql`).

## Database

- [ ] **RLS** on every public table exposed to the Data API.
- [ ] **Wallet / auth RPCs** — `service_role` only except `request_wallet_withdrawal` (`authenticated` + `auth.uid()` match).
- [ ] **No anon EXECUTE** on `SECURITY DEFINER` functions in `public`.
- [ ] Run Supabase **Database Linter** (security advisors) before each release.

## Application

- [ ] **Security headers** — `next.config.ts` (CSP baseline, HSTS on production host).
- [ ] **Rate limits** — auth, password reset, sign-up, wallet withdrawal server actions (`src/lib/security/rate-limit.ts`). Upgrade to Redis/Upstash for global limits if abuse continues.
- [ ] **Super-admin** only via `app_metadata.role = super_admin` (never user metadata / signup).
- [ ] **Middleware** protects `/dashboard`, `/organizer`, `/super-admin` routes.
- [ ] **Generic errors** on password reset (no account enumeration in UI copy).

## Operations

- [ ] Dependency audit: `npm audit` before release.
- [ ] No debug routes or test credentials in production env.
- [ ] PayMongo webhooks and secrets only in server env.

## Incident response

1. Lock RPC grants and revoke attacker sessions (migration template in repo).
2. Ban probe accounts; force sign-out for affected organizers.
3. Review `wallet_transactions` for odd descriptions (e.g. `RPC check`).
4. Reject/reverse fraudulent withdrawals; rotate keys.