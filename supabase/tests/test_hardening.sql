-- Tests for 20261208_003_harden_existing_functions.sql
-- Run after test_setup.sql, migrations 001 and 002, and test_device_sessions.sql
-- (which defines test_ctx.results / test_ctx.assert_*).
--
-- The production database has objects that are not part of the local test
-- setup (handle_new_user, rls_auto_enable, start/stop_automation,
-- set_updated_at, touch_updated_at, user_settings, profiles). They are
-- recreated here the way production has them (callable by everyone, mutable
-- search_path, plain auth.uid() policies), so the migration is exercised
-- against realistic "before" state.

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;

DELETE FROM test_ctx.results;
DELETE FROM public.run_requests;
DELETE FROM public.device_sessions;
DELETE FROM public.clips;
DELETE FROM auth.users;

-- ---------------------------------------------------------------------------
-- Production-like fixtures
-- ---------------------------------------------------------------------------
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'automation_mode') THEN
    CREATE TYPE public.automation_mode AS ENUM ('typing', 'scrolling');
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.user_settings (
  user_id uuid PRIMARY KEY REFERENCES auth.users (id) ON DELETE CASCADE,
  scroll_enabled boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.user_settings ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "user_settings_select_own" ON public.user_settings;
CREATE POLICY "user_settings_select_own" ON public.user_settings FOR SELECT USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "user_settings_insert_own" ON public.user_settings;
CREATE POLICY "user_settings_insert_own" ON public.user_settings FOR INSERT WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "user_settings_update_own" ON public.user_settings;
CREATE POLICY "user_settings_update_own" ON public.user_settings FOR UPDATE USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

CREATE TABLE IF NOT EXISTS public.profiles (
  user_id uuid PRIMARY KEY REFERENCES auth.users (id) ON DELETE CASCADE,
  username text NOT NULL
);
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "profiles_select_own" ON public.profiles;
CREATE POLICY "profiles_select_own" ON public.profiles FOR SELECT USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "profiles_insert_own" ON public.profiles;
CREATE POLICY "profiles_insert_own" ON public.profiles FOR INSERT WITH CHECK (auth.uid() = user_id);

CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$ begin insert into public.user_settings (user_id) values (new.id) on conflict (user_id) do nothing; return new; end; $$;

CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger LANGUAGE plpgsql
AS $$ begin new.updated_at = now(); return new; end; $$;

CREATE OR REPLACE FUNCTION public.touch_updated_at()
RETURNS trigger LANGUAGE plpgsql
AS $$ begin new.updated_at = now(); return new; end; $$;

CREATE OR REPLACE FUNCTION public.rls_auto_enable()
RETURNS event_trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog'
AS $$
DECLARE cmd record;
BEGIN
  FOR cmd IN SELECT * FROM pg_event_trigger_ddl_commands()
             WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
               AND object_type IN ('table','partitioned table')
  LOOP
    IF cmd.schema_name = 'public' THEN
      EXECUTE format('alter table if exists %s enable row level security', cmd.object_identity);
    END IF;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.stop_automation()
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path TO 'public'
AS $$ select 1 $$;

CREATE OR REPLACE FUNCTION public.start_automation(p_clip_id uuid, p_mode public.automation_mode)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$ begin raise exception 'Clip not found'; end; $$;

GRANT EXECUTE ON FUNCTION public.start_automation(uuid, public.automation_mode), public.stop_automation()
  TO anon, authenticated, service_role;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();
DROP TRIGGER IF EXISTS clips_set_updated_at ON public.clips;
CREATE TRIGGER clips_set_updated_at BEFORE UPDATE ON public.clips
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
DROP TRIGGER IF EXISTS run_requests_set_updated_at ON public.run_requests;
CREATE TRIGGER run_requests_set_updated_at BEFORE UPDATE ON public.run_requests
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
DROP EVENT TRIGGER IF EXISTS ensure_rls;
CREATE EVENT TRIGGER ensure_rls ON ddl_command_end
  WHEN TAG IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
  EXECUTE FUNCTION public.rls_auto_enable();

-- Reset to the "before" state so this file can be re-run on the same database
GRANT EXECUTE ON FUNCTION public.handle_new_user(), public.rls_auto_enable(),
  public.set_updated_at(), public.touch_updated_at() TO PUBLIC, anon, authenticated, service_role;
ALTER FUNCTION public.set_updated_at() RESET search_path;
ALTER FUNCTION public.touch_updated_at() RESET search_path;
DROP INDEX IF EXISTS public.run_requests_claimed_by_device_idx;
GRANT ALL ON public.device_sessions TO anon, authenticated, service_role;
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT tablename, policyname, cmd, qual, with_check FROM pg_policies
           WHERE schemaname = 'public'
             AND tablename IN ('clips', 'profiles', 'run_requests', 'user_settings', 'device_sessions')
             AND (qual LIKE '%SELECT auth.uid()%' OR with_check LIKE '%SELECT auth.uid()%')
  LOOP
    IF r.qual IS NOT NULL THEN
      EXECUTE format('ALTER POLICY %I ON public.%I USING (auth.uid() = user_id)', r.policyname, r.tablename);
    END IF;
    IF r.with_check IS NOT NULL THEN
      EXECUTE format('ALTER POLICY %I ON public.%I WITH CHECK (auth.uid() = user_id)', r.policyname, r.tablename);
    END IF;
  END LOOP;
END $$;

-- Supabase-style privileges for the test roles
GRANT USAGE ON SCHEMA public, auth, test_ctx TO anon, authenticated, service_role;
GRANT CREATE ON SCHEMA public TO authenticated;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_ctx TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.uid() TO anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA test_ctx TO anon, authenticated, service_role;
GRANT ALL ON public.device_sessions, public.run_requests, public.clips,
             public.user_settings, public.profiles TO anon, authenticated, service_role;
GRANT INSERT, SELECT ON auth.users TO authenticated;

INSERT INTO auth.users (id, email) VALUES
  ('11111111-1111-1111-1111-111111111111', 'alice@test.local'),
  ('22222222-2222-2222-2222-222222222222', 'bob@test.local');

INSERT INTO public.clips (id, user_id, name, content) VALUES
  ('cccccccc-cccc-cccc-cccc-cccccccccc01', '11111111-1111-1111-1111-111111111111', 'Alice clip', 'alice'),
  ('cccccccc-cccc-cccc-cccc-cccccccccc02', '22222222-2222-2222-2222-222222222222', 'Bob clip', 'bob');
INSERT INTO public.device_sessions (id, user_id, device_id, device_name) VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01', '11111111-1111-1111-1111-111111111111', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeee01', 'Alice device'),
  ('bbbbbbbb-aaaa-aaaa-aaaa-aaaaaaaaaa01', '22222222-2222-2222-2222-222222222222', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeee02', 'Bob device');

-- Snapshot of the policies before the migration
CREATE TEMP TABLE pre_policies AS
  SELECT tablename, policyname, cmd, roles::text AS roles
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename IN ('clips', 'profiles', 'run_requests', 'user_settings', 'device_sessions');

-- ---------------------------------------------------------------------------
-- TEST H0: fixtures really reproduce the production problems
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST H0: before-state reproduces the advisor findings'; END $$;

SELECT test_ctx.assert_true('before_secdef_callable_by_anon',
  has_function_privilege('anon', 'public.handle_new_user()', 'EXECUTE')
  AND has_function_privilege('anon', 'public.rls_auto_enable()', 'EXECUTE')
  AND has_function_privilege('anon', 'public.stop_automation()', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.start_automation(uuid, public.automation_mode)', 'EXECUTE'),
  'before the migration anon/authenticated can execute the SECURITY DEFINER functions');

SELECT test_ctx.assert_true('before_search_path_mutable',
  (SELECT proconfig IS NULL FROM pg_proc WHERE oid = 'public.set_updated_at()'::regprocedure),
  'set_updated_at has no search_path before the migration');

SELECT test_ctx.assert_true('before_claimed_by_device_unindexed',
  NOT EXISTS (SELECT 1 FROM pg_indexes WHERE tablename = 'run_requests' AND indexdef ILIKE '%(claimed_by_device)%'),
  'no index on claimed_by_device before the migration');

SELECT test_ctx.assert_true('before_plain_auth_uid_policies',
  (SELECT count(*) FROM pg_policies WHERE schemaname = 'public' AND qual = '(auth.uid() = user_id)') > 5,
  'policies use plain auth.uid() before the migration');

-- ---------------------------------------------------------------------------
-- Apply migration 003 (twice, to prove idempotency)
-- ---------------------------------------------------------------------------
\i /workspace/supabase/migrations/20261208_003_harden_existing_functions.sql
\i /workspace/supabase/migrations/20261208_003_harden_existing_functions.sql

-- ---------------------------------------------------------------------------
-- TEST H1: EXECUTE privileges
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST H1: EXECUTE privileges'; END $$;

SELECT test_ctx.assert_true('after_no_anon_or_authenticated_execute',
  NOT EXISTS (
    SELECT 1
    FROM unnest(ARRAY[
      'public.handle_new_user()'::regprocedure,
      'public.rls_auto_enable()'::regprocedure,
      'public.set_updated_at()'::regprocedure,
      'public.touch_updated_at()'::regprocedure,
      'public.start_automation(uuid, public.automation_mode)'::regprocedure,
      'public.stop_automation()'::regprocedure]) f(oid),
    unnest(ARRAY['anon', 'authenticated']) r(role)
    WHERE has_function_privilege(r.role, f.oid, 'EXECUTE')),
  'anon and authenticated cannot execute any of the six functions');

SELECT test_ctx.assert_true('after_no_public_execute',
  NOT EXISTS (
    SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
    WHERE p.oid IN ('public.handle_new_user()'::regprocedure, 'public.rls_auto_enable()'::regprocedure,
                    'public.set_updated_at()'::regprocedure, 'public.touch_updated_at()'::regprocedure,
                    'public.start_automation(uuid, public.automation_mode)'::regprocedure,
                    'public.stop_automation()'::regprocedure)
      AND a.grantee = 0 AND a.privilege_type = 'EXECUTE'),
  'PUBLIC has no EXECUTE on the six functions');

SELECT test_ctx.assert_true('app_rpcs_still_callable_by_authenticated',
  has_function_privilege('authenticated', 'public.device_session_heartbeat(uuid)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.acknowledge_run_delivery(uuid, uuid)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.get_run_delivery_status(uuid, integer)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.user_clips_metadata(uuid)', 'EXECUTE'),
  'RPCs the app calls keep EXECUTE for authenticated');

SET ROLE anon;
SELECT test_ctx.assert_raises('anon_cannot_call_handle_new_user',
  $$SELECT public.handle_new_user()$$, 'permission denied');
SELECT test_ctx.assert_raises('anon_cannot_call_stop_automation',
  $$SELECT public.stop_automation()$$, 'permission denied');
RESET ROLE;
SET ROLE authenticated;
SELECT test_ctx.assert_raises('authenticated_cannot_call_start_automation',
  $$SELECT public.start_automation('cccccccc-cccc-cccc-cccc-cccccccccc01', 'typing')$$, 'permission denied');
SELECT test_ctx.assert_raises('authenticated_cannot_call_rls_auto_enable',
  $$SELECT public.rls_auto_enable()$$, 'permission denied');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- TEST H2: the triggers still run now that clients cannot execute the functions
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST H2: triggers still fire'; END $$;

-- handle_new_user (AFTER INSERT on auth.users) fired by a client role
SET ROLE authenticated;
INSERT INTO auth.users (id, email) VALUES ('33333333-3333-3333-3333-333333333333', 'carol@test.local');
RESET ROLE;
SELECT test_ctx.assert_true('signup_trigger_creates_user_settings',
  EXISTS (SELECT 1 FROM public.user_settings WHERE user_id = '33333333-3333-3333-3333-333333333333'),
  'handle_new_user still creates user_settings when a non-owner role inserts into auth.users');

-- set_updated_at fired by a client role
UPDATE public.clips SET updated_at = now() - INTERVAL '1 day' WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccc01';
SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');
SET ROLE authenticated;
UPDATE public.clips SET name = 'Alice clip renamed' WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccc01';
RESET ROLE;
SELECT test_ctx.assert_true('updated_at_trigger_fires_for_authenticated',
  (SELECT updated_at > now() - INTERVAL '1 minute' FROM public.clips WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccc01'),
  'set_updated_at still runs for an authenticated update');

-- rls_auto_enable (event trigger) fired by a client role creating a table
SET ROLE authenticated;
CREATE TABLE public.hardening_probe (id int);
RESET ROLE;
SELECT test_ctx.assert_true('event_trigger_enables_rls',
  (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.hardening_probe'::regclass),
  'rls_auto_enable still enables RLS on a table created by a non-owner role');
DROP TABLE public.hardening_probe;

-- ---------------------------------------------------------------------------
-- TEST H3: search_path, index
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST H3: search_path and index'; END $$;

SELECT test_ctx.assert_true('after_search_path_pinned',
  (SELECT bool_and(proconfig IS NOT NULL AND EXISTS (SELECT 1 FROM unnest(proconfig) c WHERE c LIKE 'search_path=%'))
   FROM pg_proc WHERE oid IN ('public.set_updated_at()'::regprocedure, 'public.touch_updated_at()'::regprocedure)),
  'set_updated_at and touch_updated_at pin search_path');

SELECT test_ctx.assert_true('after_every_public_function_pins_search_path',
  NOT EXISTS (
    SELECT 1 FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.prokind = 'f'
      AND p.proname NOT IN ('assert_true')
      AND NOT EXISTS (SELECT 1 FROM unnest(COALESCE(p.proconfig, '{}')) c WHERE c LIKE 'search_path=%')),
  'every function in public pins search_path (flagged advisor 0011 resolved)');

SELECT test_ctx.assert_true('after_claimed_by_device_indexed',
  EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'run_requests'
          AND indexname = 'run_requests_claimed_by_device_idx'),
  'run_requests_claimed_by_device_idx exists');

-- ---------------------------------------------------------------------------
-- TEST H4: policies rewritten to (select auth.uid()), behavior unchanged
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST H4: RLS policies'; END $$;

SELECT test_ctx.assert_true('no_plain_auth_uid_policies_left',
  NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public'
              AND (qual LIKE '%auth.uid() = user_id%' AND qual NOT LIKE '%SELECT auth.uid()%'
                   OR with_check LIKE '%auth.uid() = user_id%' AND with_check NOT LIKE '%SELECT auth.uid()%')),
  'all own-row policies use (select auth.uid())');

SELECT test_ctx.assert_true('policy_set_unchanged',
  (SELECT count(*) FROM pre_policies) = (SELECT count(*) FROM pg_policies WHERE schemaname = 'public'
     AND tablename IN ('clips', 'profiles', 'run_requests', 'user_settings', 'device_sessions'))
  AND NOT EXISTS (
    SELECT 1 FROM pre_policies p
    WHERE NOT EXISTS (SELECT 1 FROM pg_policies q WHERE q.schemaname = 'public' AND q.tablename = p.tablename
                      AND q.policyname = p.policyname AND q.cmd = p.cmd AND q.roles::text = p.roles)),
  'same policies, commands and roles as before');

SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');
SET ROLE authenticated;
SELECT test_ctx.assert_true('alice_sees_only_own_clips',
  (SELECT count(*) FROM public.clips) = 1 AND (SELECT name FROM public.clips) = 'Alice clip renamed',
  'RLS on clips still isolates users');
SELECT test_ctx.assert_true('alice_sees_only_own_device_sessions',
  (SELECT count(*) FROM public.device_sessions) = 1,
  'RLS on device_sessions still isolates users');
SELECT test_ctx.assert_true('alice_sees_own_settings_only',
  (SELECT count(*) FROM public.user_settings) = 1
  AND (SELECT user_id FROM public.user_settings) = '11111111-1111-1111-1111-111111111111',
  'RLS on user_settings still isolates users (signup trigger created one row per user)');
UPDATE public.clips SET name = 'hijack' WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccc02';
RESET ROLE;
SELECT test_ctx.assert_true('alice_cannot_update_bobs_clip',
  (SELECT name FROM public.clips WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccc02') = 'Bob clip',
  'UPDATE on another user''s clip changes nothing');

SET ROLE authenticated;
SELECT test_ctx.assert_raises('alice_cannot_insert_clip_for_bob',
  $$INSERT INTO public.clips (user_id, name) VALUES ('22222222-2222-2222-2222-222222222222', 'forged')$$,
  'row-level security');
SELECT test_ctx.assert_raises('alice_cannot_reassign_device_session',
  $$UPDATE public.device_sessions SET user_id = '22222222-2222-2222-2222-222222222222' WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01'$$,
  'row-level security');
UPDATE public.device_sessions SET device_name = 'Alice renamed' WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01';
RESET ROLE;
SELECT test_ctx.assert_true('alice_can_rename_own_device',
  (SELECT device_name FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01') = 'Alice renamed',
  'own device rename still works');

-- ---------------------------------------------------------------------------
-- TEST H5: device_sessions table privileges
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST H5: device_sessions grants'; END $$;

SELECT test_ctx.assert_true('anon_has_no_device_sessions_privileges',
  NOT EXISTS (SELECT 1 FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p(priv)
              WHERE has_table_privilege('anon', 'public.device_sessions', p.priv)),
  'anon has no privileges on device_sessions');

SELECT test_ctx.assert_true('authenticated_device_sessions_privileges',
  has_table_privilege('authenticated', 'public.device_sessions', 'SELECT')
  AND has_table_privilege('authenticated', 'public.device_sessions', 'INSERT')
  AND has_table_privilege('authenticated', 'public.device_sessions', 'UPDATE')
  AND NOT has_table_privilege('authenticated', 'public.device_sessions', 'DELETE')
  AND NOT has_table_privilege('authenticated', 'public.device_sessions', 'TRUNCATE'),
  'authenticated keeps select/insert/update, loses delete/truncate');

SET ROLE anon;
SELECT test_ctx.assert_raises('anon_cannot_read_device_sessions',
  $$SELECT * FROM public.device_sessions$$, 'permission denied');
RESET ROLE;
SET ROLE authenticated;
SELECT test_ctx.assert_raises('authenticated_cannot_delete_device_sessions',
  $$DELETE FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01'$$, 'permission denied');
RESET ROLE;

SELECT test_ctx.assert_true('device_sessions_untouched',
  (SELECT count(*) FROM public.device_sessions) = 2,
  'no device_sessions rows were lost');

-- A new device can still register for a signed-in user
SELECT test_ctx.set_user('22222222-2222-2222-2222-222222222222');
SET ROLE authenticated;
INSERT INTO public.device_sessions (user_id, device_id, device_name)
VALUES ('22222222-2222-2222-2222-222222222222', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeee09', 'Bob device 2');
RESET ROLE;
SELECT test_ctx.assert_true('authenticated_can_register_device',
  (SELECT count(*) FROM public.device_sessions WHERE user_id = '22222222-2222-2222-2222-222222222222') = 2,
  'signed-in user can still register a device session');

-- ---------------------------------------------------------------------------
-- Summary
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE ''; RAISE NOTICE '========== HARDENING TEST SUMMARY =========='; END $$;

SELECT test_name, CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS result, message
FROM test_ctx.results ORDER BY test_name;

SELECT COUNT(*) FILTER (WHERE passed) AS passed,
       COUNT(*) FILTER (WHERE NOT passed) AS failed,
       COUNT(*) AS total
FROM test_ctx.results;

DO $$
DECLARE v_failed int;
BEGIN
  SELECT COUNT(*) INTO v_failed FROM test_ctx.results WHERE NOT passed;
  IF v_failed > 0 THEN
    RAISE EXCEPTION '% hardening tests failed', v_failed;
  END IF;
  RAISE NOTICE 'All hardening tests passed!';
END $$;
