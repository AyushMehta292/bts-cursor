# Database Migrations

This directory contains SQL migrations that must be applied to the Supabase project.

## Migration Files

### 20261208_001_device_sessions.sql

Creates the device session infrastructure:
- `device_sessions` table for tracking extension installs
- Adds `target_device_id` and `ack_seq` columns to `run_requests`
- Functions for session heartbeat (throttled to 1 write/hour) and expiry

### 20261208_002_clip_limits.sql

Adds per-user clip limits:
- 500 clips maximum per user
- 5 MB total clip content per user
- Trigger-based enforcement (not just UI validation)
- `version` column on clips for change detection

## How to Apply

1. Go to your Supabase Dashboard
2. Navigate to SQL Editor
3. Paste the contents of each migration file **in order**
4. Execute each migration

**Do NOT run these against production without testing on a preview/staging database first.**

## Backward Compatibility

All migrations are designed to be additive and backward compatible:
- Use `IF NOT EXISTS` for all CREATE statements
- Use `ADD COLUMN IF NOT EXISTS` for all ALTER TABLE statements
- No DROP or RENAME statements
- Existing extension versions will continue to work:
  - NULL `target_device_id` means "any device" (legacy behavior)
  - NULL `expires_at` is treated as `created_at + 30 days`

## Supabase Auth Rate Limits and Protections

Supabase Auth provides built-in protections that this application relies on:

### Rate Limiting

- **Sign-up**: 5 requests per hour per email (configurable in Supabase Dashboard)
- **Sign-in**: 60 requests per hour per IP (default)
- **Password reset**: 60 requests per hour per email
- **Token refresh**: No explicit limit, but requires valid session

These limits are enforced at the Supabase Auth level and apply automatically.

### User Enumeration Protection

Supabase Auth has built-in enumeration protection:
- Failed sign-in with non-existent email returns the same error as wrong password
- Sign-up with existing email sends a "confirm your email" message rather than "email exists"
- Our custom `username@bypass.local` email pattern provides additional protection since:
  - Usernames are only 3-20 chars, lowercase alphanumeric + underscore
  - The `@bypass.local` domain is never exposed to users
  - Login errors show "Invalid username or password" not "User not found"

### Password Hashing

- Supabase Auth uses bcrypt for password hashing (not scrypt)
- Minimum password length: 6 characters (configurable)
- No additional hashing needed in application code

### What's Not Covered (and doesn't need to be)

- **Custom endpoint rate limiting**: The app has no custom server endpoints; all data access goes through Supabase's PostgREST which has its own rate limits
- **Brute force IP blocking**: Handled by Supabase infrastructure
- **CAPTCHA**: Can be enabled in Supabase Dashboard if needed

## Session Expiry Implementation

Device sessions expire after 30 days of inactivity using a sliding window:

1. `expires_at` is set to `now() + 30 days` on session creation
2. The `device_session_heartbeat()` function extends `expires_at` by 30 days on each call
3. Heartbeat writes are throttled to once per hour to reduce database load
4. `prune_expired_device_sessions()` can be called periodically (e.g., via pg_cron) to clean up

## Security hardening of database functions

- `prune_expired_device_sessions()` is admin only: EXECUTE is revoked from
  `PUBLIC`, `anon` and `authenticated`, and granted to `service_role`. Run it
  from pg_cron or the SQL editor (as `postgres`), not from the app.
- Prune only deletes expired sessions that are **not revoked** and that no
  `run_requests` row points at. Revoked rows are kept so a revoke stays in
  effect.
- Clients cannot delete `device_sessions` rows (there is no DELETE policy), and
  once `revoked_at` is set it cannot be cleared (trigger
  `device_sessions_keep_revocation`).
- `user_clips_metadata(p_user_id)` only returns data when `p_user_id` is the
  caller (`auth.uid()`); otherwise it returns no rows.
- Client RPCs (`device_session_heartbeat`, `acknowledge_run_delivery`,
  `get_run_delivery_status`, `user_clips_metadata`) are executable by
  `authenticated` only, not `anon`.
- Every function created by the migrations pins `search_path`.

Security tests: `supabase/tests/test_security_definer.sql`.

### 20261208_003_harden_existing_functions.sql

Fixes advisor warnings that predate the device-session work (apply after 001 and 002):
- `handle_new_user`, `rls_auto_enable`, `set_updated_at` and `touch_updated_at` are trigger-only functions; EXECUTE is revoked from `PUBLIC`, `anon` and `authenticated` (Postgres only checks EXECUTE when a trigger is created, so the triggers keep firing).
- `start_automation` / `stop_automation` are unused leftovers that reference a table and columns that no longer exist; client EXECUTE is revoked (the functions are kept).
- `set_updated_at` and `touch_updated_at` get a pinned `search_path`.
- New index `run_requests_claimed_by_device_idx` on the `claimed_by_device` foreign key.
- Own-row RLS policies on `clips`, `profiles`, `run_requests`, `user_settings` and `device_sessions` use `(select auth.uid())` (same rule, evaluated once per query). Only policies whose expression is exactly `auth.uid() = user_id` are changed.
- `device_sessions`: `anon` loses all table privileges and `authenticated` loses DELETE, TRUNCATE, REFERENCES and TRIGGER (select/insert/update stay).

Tests: `supabase/tests/test_hardening.sql`.

For backward compatibility:
- NULL `expires_at` is treated as `created_at + 30 days`
- The `device_session_effective_expires_at()` function handles this calculation
