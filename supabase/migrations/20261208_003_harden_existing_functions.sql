-- Migration: Harden pre-existing functions, policies and indexes
-- Fixes Supabase advisor warnings that predate the device-session work.
-- Additive and idempotent: no tables or data are dropped or rewritten. Every
-- statement is guarded, so it is safe to re-run and safe on a database where
-- some of these objects do not exist.
--
-- Apply after 20261208_001_device_sessions.sql and 20261208_002_clip_limits.sql.

-- ---------------------------------------------------------------------------
-- 1. Trigger-only functions must not be callable through the API
--
-- handle_new_user (trigger on auth.users), rls_auto_enable (event trigger),
-- set_updated_at and touch_updated_at (row triggers) are only ever run by the
-- database itself. Postgres checks EXECUTE only when a trigger is created, not
-- when it fires, so revoking client access does not stop them from running.
-- The two SECURITY DEFINER ones were callable by anon/authenticated through
-- /rest/v1/rpc/<name>.
--
-- start_automation / stop_automation are leftovers from an earlier version of
-- the app: they reference public.automation_commands and clips columns that no
-- longer exist, so they already fail when called, and neither the portal nor
-- the extension calls them. Their client access is revoked as well.
-- (The functions are kept; only EXECUTE for PUBLIC, anon and authenticated is
-- removed. Re-grant with GRANT EXECUTE if anything ever needs them again.)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_sig text;
  v_oid regprocedure;
  v_role text;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY[
    'public.handle_new_user()',
    'public.rls_auto_enable()',
    'public.set_updated_at()',
    'public.touch_updated_at()',
    'public.start_automation(uuid, public.automation_mode)',
    'public.stop_automation()'
  ] LOOP
    BEGIN
      v_oid := to_regprocedure(v_sig);
    EXCEPTION WHEN OTHERS THEN
      v_oid := NULL;  -- e.g. type public.automation_mode does not exist
    END;

    IF v_oid IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', v_oid);
      FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_role) THEN
          EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', v_oid, v_role);
        END IF;
      END LOOP;
    END IF;
  END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- 2. Pin search_path on the updated_at trigger functions
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_sig text;
  v_oid regprocedure;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY['public.set_updated_at()', 'public.touch_updated_at()'] LOOP
    v_oid := to_regprocedure(v_sig);
    IF v_oid IS NOT NULL THEN
      EXECUTE format('ALTER FUNCTION %s SET search_path = public, pg_temp', v_oid);
    END IF;
  END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- 3. Index the claimed_by_device foreign key
-- (used by ON DELETE SET NULL on device_sessions and by prune lookups)
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('public.run_requests') IS NOT NULL
     AND EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_schema = 'public' AND table_name = 'run_requests'
                   AND column_name = 'claimed_by_device') THEN
    CREATE INDEX IF NOT EXISTS run_requests_claimed_by_device_idx
      ON public.run_requests (claimed_by_device)
      WHERE claimed_by_device IS NOT NULL;
  END IF;
END;
$$;

-- ---------------------------------------------------------------------------
-- 4. RLS policies: evaluate auth.uid() once per query instead of once per row
--
-- Rewrites `auth.uid() = user_id` to `(select auth.uid()) = user_id` in place
-- with ALTER POLICY (atomic; the policy name, command and roles are unchanged,
-- and the rule it enforces is identical). Only policies whose expression is
-- exactly `(auth.uid() = user_id)` are touched, so custom policies are never
-- overwritten. After the rewrite the expression no longer matches, which makes
-- re-runs a no-op.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  r record;
  v_cond constant text := '((select auth.uid()) = user_id)';
BEGIN
  FOR r IN
    SELECT schemaname, tablename, policyname, cmd, qual, with_check
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('clips', 'profiles', 'run_requests', 'user_settings', 'device_sessions')
      AND (qual = '(auth.uid() = user_id)' OR with_check = '(auth.uid() = user_id)')
  LOOP
    IF r.cmd = 'INSERT' THEN
      EXECUTE format('ALTER POLICY %I ON %I.%I WITH CHECK %s',
                     r.policyname, r.schemaname, r.tablename, v_cond);
    ELSIF r.cmd IN ('SELECT', 'DELETE') THEN
      EXECUTE format('ALTER POLICY %I ON %I.%I USING %s',
                     r.policyname, r.schemaname, r.tablename, v_cond);
    ELSE
      -- UPDATE / ALL: rewrite whichever expressions the policy has
      EXECUTE format('ALTER POLICY %I ON %I.%I USING %s',
                     r.policyname, r.schemaname, r.tablename, v_cond);
      IF r.with_check IS NOT NULL THEN
        EXECUTE format('ALTER POLICY %I ON %I.%I WITH CHECK %s',
                       r.policyname, r.schemaname, r.tablename, v_cond);
      END IF;
    END IF;
  END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- 5. device_sessions table privileges (defense in depth on top of RLS)
--
-- Supabase's default privileges grant everything on new tables to anon and
-- authenticated. Signed-out visitors never need this table, and signed-in
-- clients must not delete rows (no DELETE policy) or truncate the table.
-- Select/insert/update stay with authenticated so the app works unchanged.
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('public.device_sessions') IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
      EXECUTE 'REVOKE ALL ON TABLE public.device_sessions FROM anon';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
      EXECUTE 'REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.device_sessions FROM authenticated';
    END IF;
  END IF;
END;
$$;
