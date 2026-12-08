-- Security tests for SECURITY DEFINER functions and device-session revocation
-- Run after test_setup.sql, both migrations, and the other test suites
-- (uses test_ctx.results / test_ctx.assert_* defined in test_device_sessions.sql).
--
-- Simulates the Supabase roles anon / authenticated / service_role. The roles
-- are created here if missing (plain local Postgres). Tests switch to those
-- roles with SET ROLE so function EXECUTE grants and RLS are enforced
-- (the superuser running the suite bypasses both).

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN;
  END IF;
END $$;

-- Supabase grants table access to these roles and relies on RLS for rows.
GRANT USAGE ON SCHEMA public, auth, test_ctx TO anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_ctx TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.uid() TO anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA test_ctx TO anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.device_sessions, public.run_requests, public.clips TO anon, authenticated, service_role;

-- Re-apply migrations so grants are evaluated with the roles present (idempotent).
\i /workspace/supabase/migrations/20261208_001_device_sessions.sql
\i /workspace/supabase/migrations/20261208_002_clip_limits.sql

DELETE FROM test_ctx.results;
DELETE FROM public.run_requests;
DELETE FROM public.device_sessions;
DELETE FROM public.clips;
DELETE FROM auth.users;

INSERT INTO auth.users (id, email) VALUES
  ('11111111-1111-1111-1111-111111111111', 'alice@test.local'),
  ('22222222-2222-2222-2222-222222222222', 'bob@test.local');

INSERT INTO public.clips (id, user_id, name, content) VALUES
  ('cccccccc-cccc-cccc-cccc-cccccccccc01', '11111111-1111-1111-1111-111111111111', 'Alice clip', 'alice'),
  ('cccccccc-cccc-cccc-cccc-cccccccccc02', '22222222-2222-2222-2222-222222222222', 'Bob clip', 'bob');

-- Alice: one revoked device, one expired (unreferenced), one expired (referenced
-- by a run), one active.
INSERT INTO public.device_sessions (id, user_id, device_id, device_name, created_at, expires_at, revoked_at) VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01', '11111111-1111-1111-1111-111111111111', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeee01', 'Alice revoked',  now() - INTERVAL '2 days',  now() + INTERVAL '28 days', now() - INTERVAL '1 hour'),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa02', '11111111-1111-1111-1111-111111111111', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeee02', 'Alice expired',  now() - INTERVAL '40 days', now() - INTERVAL '10 days', NULL),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa03', '11111111-1111-1111-1111-111111111111', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeee03', 'Alice expired referenced', now() - INTERVAL '40 days', now() - INTERVAL '10 days', NULL),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa04', '11111111-1111-1111-1111-111111111111', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeee04', 'Alice active',   now(), now() + INTERVAL '30 days', NULL);

-- A run targeted at the revoked device, and one targeted at the expired referenced device
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id) VALUES
  ('dddddddd-dddd-dddd-dddd-dddddddddd01', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccc01', 'pending', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01'),
  ('dddddddd-dddd-dddd-dddd-dddddddddd02', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccc01', 'pending', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa03');

-- ---------------------------------------------------------------------------
-- TEST S1: EXECUTE privileges
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST S1: EXECUTE privileges'; END $$;

SELECT test_ctx.assert_true('priv_prune_not_public',
  NOT EXISTS (
    SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
    WHERE p.proname = 'prune_expired_device_sessions' AND a.grantee = 0 AND a.privilege_type = 'EXECUTE'),
  'PUBLIC has no EXECUTE on prune_expired_device_sessions');

SELECT test_ctx.assert_true('priv_prune_not_anon',
  NOT has_function_privilege('anon', 'public.prune_expired_device_sessions()', 'EXECUTE'),
  'anon cannot execute prune_expired_device_sessions');

SELECT test_ctx.assert_true('priv_prune_not_authenticated',
  NOT has_function_privilege('authenticated', 'public.prune_expired_device_sessions()', 'EXECUTE'),
  'authenticated cannot execute prune_expired_device_sessions');

SELECT test_ctx.assert_true('priv_prune_service_role',
  has_function_privilege('service_role', 'public.prune_expired_device_sessions()', 'EXECUTE'),
  'service_role can execute prune_expired_device_sessions');

SELECT test_ctx.assert_true('priv_client_rpcs_authenticated_only',
  has_function_privilege('authenticated', 'public.device_session_heartbeat(uuid)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.acknowledge_run_delivery(uuid, uuid)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.get_run_delivery_status(uuid, integer)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.user_clips_metadata(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.device_session_heartbeat(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.acknowledge_run_delivery(uuid, uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.get_run_delivery_status(uuid, integer)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.user_clips_metadata(uuid)', 'EXECUTE'),
  'client RPCs: authenticated yes, anon no');

SELECT test_ctx.assert_true('priv_no_public_execute_on_any_migration_function',
  NOT EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace,
    aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
    WHERE n.nspname = 'public'
      AND p.proname IN ('prune_expired_device_sessions','device_session_heartbeat','acknowledge_run_delivery',
                        'get_run_delivery_status','user_clips_metadata','user_clips_total_bytes','user_clips_count',
                        'enforce_targeted_run_claim','enforce_clip_limits','increment_clip_version',
                        'device_sessions_keep_revocation')
      AND a.grantee = 0 AND a.privilege_type = 'EXECUTE'),
  'no migration function grants EXECUTE to PUBLIC');

SELECT test_ctx.assert_true('search_path_pinned_on_all_migration_functions',
  NOT EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN ('prune_expired_device_sessions','device_session_heartbeat','acknowledge_run_delivery',
                        'get_run_delivery_status','user_clips_metadata','user_clips_total_bytes','user_clips_count',
                        'enforce_targeted_run_claim','enforce_clip_limits','increment_clip_version',
                        'device_sessions_keep_revocation','device_session_effective_expires_at','is_device_session_active')
      AND NOT EXISTS (
        SELECT 1 FROM unnest(COALESCE(p.proconfig, '{}')) c WHERE c LIKE 'search_path=%')),
  'every migration function pins search_path');

-- Calls as anon / authenticated are rejected
SELECT test_ctx.set_user(NULL);
SET ROLE anon;
SELECT test_ctx.assert_raises('anon_call_prune_denied',
  $$SELECT public.prune_expired_device_sessions()$$, 'permission denied');
SELECT test_ctx.assert_raises('anon_call_metadata_denied',
  $$SELECT * FROM public.user_clips_metadata('11111111-1111-1111-1111-111111111111')$$, 'permission denied');
RESET ROLE;

SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');
SET ROLE authenticated;
SELECT test_ctx.assert_raises('authenticated_call_prune_denied',
  $$SELECT public.prune_expired_device_sessions()$$, 'permission denied');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- TEST S2: user_clips_metadata only returns the caller's own data
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST S2: user_clips_metadata ownership'; END $$;

SET ROLE authenticated;
SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');
SELECT test_ctx.assert_true('metadata_own_user_ok',
  (SELECT clip_count FROM public.user_clips_metadata('11111111-1111-1111-1111-111111111111')) = 1,
  'Alice gets her own metadata');

SELECT test_ctx.assert_true('metadata_other_user_empty',
  NOT EXISTS (SELECT 1 FROM public.user_clips_metadata('22222222-2222-2222-2222-222222222222')),
  'Alice gets no rows when asking for Bob');

SELECT test_ctx.set_user(NULL);
SELECT test_ctx.assert_true('metadata_no_auth_uid_empty',
  NOT EXISTS (SELECT 1 FROM public.user_clips_metadata('11111111-1111-1111-1111-111111111111')),
  'No rows when auth.uid() is null');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- TEST S3: clients cannot delete device sessions
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST S3: no client DELETE on device_sessions'; END $$;

SELECT test_ctx.assert_true('no_delete_policy_on_device_sessions',
  NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'device_sessions' AND cmd = 'DELETE'),
  'device_sessions has no DELETE policy');

SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');
SET ROLE authenticated;
DO $$
DECLARE v_deleted int;
BEGIN
  WITH d AS (
    DELETE FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01' RETURNING 1
  ) SELECT count(*) INTO v_deleted FROM d;
  PERFORM test_ctx.assert_true('authenticated_cannot_delete_revoked_session', v_deleted = 0,
    'authenticated deleted ' || v_deleted || ' revoked device_sessions rows (expected 0)');
END $$;
RESET ROLE;

SELECT test_ctx.assert_true('revoked_session_still_exists',
  EXISTS (SELECT 1 FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01' AND revoked_at IS NOT NULL),
  'revoked session row is still present');

-- ---------------------------------------------------------------------------
-- TEST S4: a revoked session cannot be un-revoked by the client
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST S4: revocation is permanent'; END $$;

SET ROLE authenticated;
SELECT test_ctx.assert_raises('authenticated_cannot_clear_revoked_at',
  $$UPDATE public.device_sessions SET revoked_at = NULL WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01'$$,
  'cannot be un-revoked');
RESET ROLE;

-- Renaming an active device still works
SET ROLE authenticated;
UPDATE public.device_sessions SET device_name = 'Alice renamed' WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa04';
RESET ROLE;
SELECT test_ctx.assert_true('rename_active_device_ok',
  (SELECT device_name FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa04') = 'Alice renamed',
  'owner can still rename an active device');

-- ---------------------------------------------------------------------------
-- TEST S5: prune keeps revoked rows and referenced expired rows
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST S5: prune behaviour'; END $$;

SELECT public.prune_expired_device_sessions() AS pruned_count;

SELECT test_ctx.assert_true('prune_keeps_revoked',
  EXISTS (SELECT 1 FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01'),
  'revoked session kept by prune');

SELECT test_ctx.assert_true('prune_deletes_expired_unreferenced',
  NOT EXISTS (SELECT 1 FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa02'),
  'expired unreferenced session deleted by prune');

SELECT test_ctx.assert_true('prune_keeps_expired_referenced',
  EXISTS (SELECT 1 FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa03'),
  'expired session referenced by a run kept by prune');

SELECT test_ctx.assert_true('prune_keeps_active',
  EXISTS (SELECT 1 FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa04'),
  'active session kept by prune');

SELECT test_ctx.assert_true('targeted_runs_keep_target_after_prune',
  (SELECT target_device_id FROM public.run_requests WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddd01') = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01'
  AND (SELECT target_device_id FROM public.run_requests WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddd02') = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa03',
  'runs still point at their target devices after prune');

-- After prune, the revoked device still cannot claim its targeted run,
-- and another device cannot claim it either.
SELECT test_ctx.assert_raises('revoked_device_still_blocked_after_prune',
  $$UPDATE public.run_requests SET status = 'claimed', claimed_by_device = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa01' WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddd01'$$,
  'Revoked device cannot claim runs');

SELECT test_ctx.assert_raises('other_device_still_blocked_from_revoked_target_after_prune',
  $$UPDATE public.run_requests SET status = 'claimed', claimed_by_device = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa04' WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddd01'$$,
  'Targeted run can only be claimed by its target device');

SELECT test_ctx.assert_raises('legacy_claim_blocked_from_revoked_target_after_prune',
  $$UPDATE public.run_requests SET status = 'claimed' WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddd01'$$,
  'Targeted run can only be claimed by its target device');

-- ---------------------------------------------------------------------------
-- TEST S6: triggers still fire for authenticated (trigger functions had
-- EXECUTE revoked from PUBLIC)
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST S6: triggers work for authenticated'; END $$;

SET ROLE authenticated;
INSERT INTO public.clips (id, user_id, name, content)
VALUES ('cccccccc-cccc-cccc-cccc-cccccccccc03', '11111111-1111-1111-1111-111111111111', 'Alice clip 2', 'more');
UPDATE public.clips SET content = 'more edited' WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccc03';
RESET ROLE;

SELECT test_ctx.assert_true('clip_triggers_fire_for_authenticated',
  (SELECT version FROM public.clips WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccc03') = 2,
  'clip insert/update triggers ran for authenticated');

SET ROLE authenticated;
INSERT INTO public.run_requests (id, user_id, clip_id, status)
VALUES ('dddddddd-dddd-dddd-dddd-dddddddddd03', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccc01', 'pending');
UPDATE public.run_requests SET status = 'claimed', claimed_by_device = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaa04'
WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddd03';
RESET ROLE;

SELECT test_ctx.assert_true('run_claim_trigger_allows_active_device',
  (SELECT status FROM public.run_requests WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddd03') = 'claimed',
  'active device claimed a non-targeted run as authenticated');

-- ---------------------------------------------------------------------------
-- TEST S7: deleting the auth user still cascades (account deletion)
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST S7: account deletion cascade'; END $$;

DELETE FROM auth.users WHERE id = '22222222-2222-2222-2222-222222222222';
SELECT test_ctx.assert_true('user_delete_cascades',
  NOT EXISTS (SELECT 1 FROM public.clips WHERE user_id = '22222222-2222-2222-2222-222222222222'),
  'deleting auth user cascades to clips');

-- ---------------------------------------------------------------------------
-- Summary
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE ''; RAISE NOTICE '========== SECURITY DEFINER TEST SUMMARY =========='; END $$;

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
    RAISE EXCEPTION '% security tests failed', v_failed;
  END IF;
  RAISE NOTICE 'All security tests passed!';
END $$;
