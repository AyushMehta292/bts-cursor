-- Test suite for device_sessions migration
-- Run after test_setup.sql and the migration

-- Test counter
CREATE TABLE IF NOT EXISTS test_ctx.results (
  test_name text,
  passed boolean,
  message text
);

CREATE OR REPLACE FUNCTION test_ctx.assert_true(p_test_name text, p_condition boolean, p_message text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  INSERT INTO test_ctx.results (test_name, passed, message)
  VALUES (p_test_name, p_condition, COALESCE(p_message, CASE WHEN p_condition THEN 'OK' ELSE 'FAILED' END));
  
  IF NOT p_condition THEN
    RAISE NOTICE 'FAILED: % - %', p_test_name, p_message;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION test_ctx.assert_raises(p_test_name text, p_sql text, p_expected_error text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
  v_raised boolean := false;
  v_error_message text;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    v_raised := true;
    v_error_message := SQLERRM;
  END;
  
  IF v_raised THEN
    IF p_expected_error IS NOT NULL AND v_error_message NOT ILIKE '%' || p_expected_error || '%' THEN
      PERFORM test_ctx.assert_true(p_test_name, false, 'Raised but wrong error: ' || v_error_message);
    ELSE
      PERFORM test_ctx.assert_true(p_test_name, true, 'Raised as expected: ' || v_error_message);
    END IF;
  ELSE
    PERFORM test_ctx.assert_true(p_test_name, false, 'Expected exception but none raised');
  END IF;
END;
$$;

-- Clean up any previous test data
DELETE FROM test_ctx.results;
DELETE FROM public.run_requests;
DELETE FROM public.device_sessions;
DELETE FROM public.clips;
DELETE FROM auth.users;

-- Create test users
INSERT INTO auth.users (id, email) VALUES 
  ('11111111-1111-1111-1111-111111111111', 'alice@test.local'),
  ('22222222-2222-2222-2222-222222222222', 'bob@test.local');

-- ---------------------------------------------------------------------------
-- TEST 1: Migration is idempotent
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 1: Migration idempotency'; END $$;

-- Run migration again - should not error
\i /workspace/supabase/migrations/20261208_001_device_sessions.sql

SELECT test_ctx.assert_true(
  'migration_idempotent',
  EXISTS (SELECT 1 FROM information_schema.tables WHERE table_name = 'device_sessions'),
  'device_sessions table exists after re-running migration'
);

-- ---------------------------------------------------------------------------
-- TEST 2: Device session creation and RLS
-- Note: RLS isolation cannot be fully tested when running as superuser.
-- These tests verify data can be inserted with correct ownership.
-- Full RLS isolation is tested in production via Supabase.
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 2: Device session RLS (limited - superuser bypasses RLS)'; END $$;

SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');

INSERT INTO public.device_sessions (id, user_id, device_id, device_name)
VALUES ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee', 'Alice Device 1');

SELECT test_ctx.assert_true(
  'rls_own_session_visible',
  (SELECT COUNT(*) FROM public.device_sessions WHERE device_name = 'Alice Device 1') = 1,
  'Alice can see her own session'
);

-- Bob creates his own session
SELECT test_ctx.set_user('22222222-2222-2222-2222-222222222222');

INSERT INTO public.device_sessions (id, user_id, device_id, device_name)
VALUES ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', '22222222-2222-2222-2222-222222222222', 'ffffffff-ffff-ffff-ffff-ffffffffffff', 'Bob Device 1');

SELECT test_ctx.assert_true(
  'rls_bob_session_created',
  (SELECT COUNT(*) FROM public.device_sessions WHERE device_name = 'Bob Device 1') = 1,
  'Bob created his session'
);

-- Note: RLS isolation (Bob can't see Alice) tested via Supabase, not here
SELECT test_ctx.assert_true(
  'rls_policies_exist',
  EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'device_sessions' AND policyname = 'device_sessions_select_own'),
  'RLS policy device_sessions_select_own exists'
);

-- ---------------------------------------------------------------------------
-- TEST 3: Targeted run claim - success case
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 3: Targeted run claim success'; END $$;

SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');

-- Create a clip for Alice
INSERT INTO public.clips (id, user_id, name) 
VALUES ('cccccccc-cccc-cccc-cccc-cccccccccccc', '11111111-1111-1111-1111-111111111111', 'Test Clip');

-- Create a targeted run
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id)
VALUES ('dddddddd-dddd-dddd-dddd-dddddddddddd', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'pending', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');

-- Correct device claims it
UPDATE public.run_requests
SET status = 'claimed', claimed_by_device = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddddd';

SELECT test_ctx.assert_true(
  'targeted_claim_success',
  (SELECT status FROM public.run_requests WHERE id = 'dddddddd-dddd-dddd-dddd-dddddddddddd') = 'claimed',
  'Targeted run claimed successfully by correct device'
);

-- ---------------------------------------------------------------------------
-- TEST 4: Targeted run claim - wrong device blocked
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 4: Targeted run claim wrong device blocked'; END $$;

-- Create another targeted run for Alice's device
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id)
VALUES ('eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'pending', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');

-- Create a second device for Alice
INSERT INTO public.device_sessions (id, user_id, device_id, device_name)
VALUES ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaab', '11111111-1111-1111-1111-111111111111', '11111111-2222-3333-4444-555555555555', 'Alice Device 2');

-- Wrong device tries to claim
SELECT test_ctx.assert_raises(
  'targeted_claim_wrong_device_blocked',
  $$UPDATE public.run_requests SET status = 'claimed', claimed_by_device = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaab' WHERE id = 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee'$$,
  'can only be claimed by its target device'
);

-- Verify run is still pending
SELECT test_ctx.assert_true(
  'targeted_claim_still_pending',
  (SELECT status FROM public.run_requests WHERE id = 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee') = 'pending',
  'Run is still pending after wrong device claim attempt'
);

-- ---------------------------------------------------------------------------
-- TEST 5: Old extension (no claimed_by_device) blocked from targeted runs
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 5: Old extension blocked from targeted runs'; END $$;

SELECT test_ctx.assert_raises(
  'old_extension_blocked',
  $$UPDATE public.run_requests SET status = 'claimed', claimed_by_device = NULL WHERE id = 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee'$$,
  'can only be claimed by its target device'
);

-- ---------------------------------------------------------------------------
-- TEST 6: Non-targeted run (NULL target_device_id) works for any device
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 6: Non-targeted run any device'; END $$;

-- Create a non-targeted run
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id)
VALUES ('ffffffff-ffff-ffff-ffff-ffffffffffff', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'pending', NULL);

-- Any device can claim it (even without claimed_by_device - legacy extension)
UPDATE public.run_requests
SET status = 'claimed'
WHERE id = 'ffffffff-ffff-ffff-ffff-ffffffffffff';

SELECT test_ctx.assert_true(
  'non_targeted_claim_success',
  (SELECT status FROM public.run_requests WHERE id = 'ffffffff-ffff-ffff-ffff-ffffffffffff') = 'claimed',
  'Non-targeted run claimed by any device'
);

-- ---------------------------------------------------------------------------
-- TEST 7: Revoked device cannot claim runs
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 7: Revoked device blocked'; END $$;

-- Create a fresh non-targeted run
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id)
VALUES ('11111111-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'pending', NULL);

-- Revoke Alice's second device
UPDATE public.device_sessions
SET revoked_at = now()
WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaab';

-- Revoked device tries to claim
SELECT test_ctx.assert_raises(
  'revoked_device_blocked',
  $$UPDATE public.run_requests SET status = 'claimed', claimed_by_device = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaab' WHERE id = '11111111-aaaa-aaaa-aaaa-aaaaaaaaaaaa'$$,
  'Revoked device cannot'
);

-- ---------------------------------------------------------------------------
-- TEST 8: Heartbeat function works and throttles
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 8: Heartbeat function'; END $$;

-- Set Alice's device last_seen_at to 2 hours ago to trigger update
UPDATE public.device_sessions
SET last_seen_at = now() - INTERVAL '2 hours',
    expires_at = now() + INTERVAL '28 days'
WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

-- Call heartbeat
SELECT test_ctx.assert_true(
  'heartbeat_returns_true',
  public.device_session_heartbeat('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  'Heartbeat returns true for valid session'
);

-- Check expires_at was extended
SELECT test_ctx.assert_true(
  'heartbeat_extends_expiry',
  (SELECT expires_at > now() + INTERVAL '29 days' FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  'Heartbeat extended expiry to 30 days'
);

-- ---------------------------------------------------------------------------
-- TEST 9: Heartbeat on revoked session returns false
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 9: Heartbeat on revoked session'; END $$;

SELECT test_ctx.assert_true(
  'heartbeat_revoked_false',
  NOT public.device_session_heartbeat('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaab'),
  'Heartbeat returns false for revoked session'
);

-- ---------------------------------------------------------------------------
-- TEST 10: NULL expires_at treated as 30 days from created_at
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 10: NULL expires_at handling'; END $$;

-- Create session with NULL expires_at (legacy)
INSERT INTO public.device_sessions (id, user_id, device_id, device_name, expires_at, created_at)
VALUES ('cccccccc-cccc-cccc-cccc-cccccccccccc', '11111111-1111-1111-1111-111111111111', '99999999-9999-9999-9999-999999999999', 'Legacy Device', NULL, now());

SELECT test_ctx.assert_true(
  'null_expires_at_active',
  public.is_device_session_active(NULL, now(), NULL),
  'Session with NULL expires_at is active'
);

SELECT test_ctx.assert_true(
  'null_expires_at_effective',
  public.device_session_effective_expires_at(NULL, now()) > now() + INTERVAL '29 days',
  'NULL expires_at computes to created_at + 30 days'
);

-- ---------------------------------------------------------------------------
-- TEST 11: Device session format validation
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 11: Device ID format validation'; END $$;

SELECT test_ctx.assert_raises(
  'device_id_format_invalid',
  $$INSERT INTO public.device_sessions (user_id, device_id, device_name) VALUES ('11111111-1111-1111-1111-111111111111', 'invalid-id', 'Bad Device')$$,
  'violates check constraint'
);

-- ---------------------------------------------------------------------------
-- TEST 12: Acknowledge run delivery
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 12: Acknowledge delivery'; END $$;

-- Create a run claimed by Alice's first device
INSERT INTO public.run_requests (id, user_id, clip_id, status, claimed_by_device)
VALUES ('22222222-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'claimed', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');

-- Get initial ack_seq
DO $$
DECLARE
  v_initial_seq bigint;
  v_new_seq bigint;
BEGIN
  SELECT ack_seq INTO v_initial_seq FROM public.device_sessions WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  
  SELECT public.acknowledge_run_delivery('22222222-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') INTO v_new_seq;
  
  PERFORM test_ctx.assert_true(
    'ack_increments_seq',
    v_new_seq = v_initial_seq + 1,
    'Acknowledge increments ack_seq'
  );
END $$;

-- Check run has ack_seq set
SELECT test_ctx.assert_true(
  'run_has_ack_seq',
  (SELECT ack_seq FROM public.run_requests WHERE id = '22222222-aaaa-aaaa-aaaa-aaaaaaaaaaaa') IS NOT NULL,
  'Run has ack_seq after acknowledgement'
);

-- ---------------------------------------------------------------------------
-- TEST 13: Get run delivery status
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 13: Run delivery status'; END $$;

-- Claimed run should be 'delivered'
SELECT test_ctx.assert_true(
  'delivery_status_claimed',
  public.get_run_delivery_status('22222222-aaaa-aaaa-aaaa-aaaaaaaaaaaa') = 'delivered',
  'Claimed run shows as delivered'
);

-- Pending run should be 'pending'
SELECT test_ctx.assert_true(
  'delivery_status_pending',
  public.get_run_delivery_status('eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee') = 'pending',
  'Pending run shows as pending'
);

-- Create old pending run that should be expired
INSERT INTO public.run_requests (id, user_id, clip_id, status, created_at)
VALUES ('33333333-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'pending', now() - INTERVAL '5 minutes');

SELECT test_ctx.assert_true(
  'delivery_status_expired',
  public.get_run_delivery_status('33333333-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 60) = 'expired',
  'Old pending run shows as expired'
);

-- ---------------------------------------------------------------------------
-- TEST 14: Acknowledge delivery only works for claiming device
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 14: Acknowledge delivery permissions'; END $$;

-- Create a targeted run claimed by Alice's first device
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id, claimed_by_device)
VALUES ('44444444-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'claimed', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');

-- Correct device acknowledges
DO $$
DECLARE
  v_ack_seq bigint;
BEGIN
  SELECT public.acknowledge_run_delivery('44444444-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') INTO v_ack_seq;
  
  PERFORM test_ctx.assert_true(
    'ack_correct_device_succeeds',
    v_ack_seq IS NOT NULL,
    'Correct device can acknowledge delivery'
  );
END $$;

-- Wrong device tries to acknowledge (Bob's device)
SELECT test_ctx.set_user('22222222-2222-2222-2222-222222222222');

DO $$
DECLARE
  v_ack_seq bigint;
BEGIN
  SELECT public.acknowledge_run_delivery('44444444-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb') INTO v_ack_seq;
  
  PERFORM test_ctx.assert_true(
    'ack_wrong_user_returns_null',
    v_ack_seq IS NULL,
    'Wrong user cannot acknowledge delivery'
  );
END $$;

-- ---------------------------------------------------------------------------
-- TEST 15: Delivery status transitions
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 15: Delivery status transitions'; END $$;

SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');

-- Create a fresh pending targeted run
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id, created_at)
VALUES ('55555555-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'pending', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', now());

-- Should be pending initially
SELECT test_ctx.assert_true(
  'delivery_pending_initial',
  public.get_run_delivery_status('55555555-aaaa-aaaa-aaaa-aaaaaaaaaaaa') = 'pending',
  'Fresh targeted run is pending'
);

-- Claim it
UPDATE public.run_requests
SET status = 'claimed', claimed_by_device = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
WHERE id = '55555555-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

-- Should be delivered after claim
SELECT test_ctx.assert_true(
  'delivery_delivered_after_claim',
  public.get_run_delivery_status('55555555-aaaa-aaaa-aaaa-aaaaaaaaaaaa') = 'delivered',
  'Claimed run shows as delivered'
);

-- Create an old pending run (should be expired)
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id, created_at)
VALUES ('66666666-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'pending', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', now() - INTERVAL '1 minute');

-- Should be expired with 30s timeout
SELECT test_ctx.assert_true(
  'delivery_expired_after_timeout',
  public.get_run_delivery_status('66666666-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 30) = 'expired',
  'Old pending run shows as expired'
);

-- ---------------------------------------------------------------------------
-- TEST 16: Non-targeted runs have NULL delivery status semantics
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 16: Non-targeted run delivery status'; END $$;

-- Create a non-targeted run
INSERT INTO public.run_requests (id, user_id, clip_id, status, target_device_id, created_at)
VALUES ('77777777-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'cccccccc-cccc-cccc-cccc-cccccccccccc', 'pending', NULL, now());

-- Non-targeted pending run should be 'pending' 
SELECT test_ctx.assert_true(
  'non_targeted_pending',
  public.get_run_delivery_status('77777777-aaaa-aaaa-aaaa-aaaaaaaaaaaa') = 'pending',
  'Non-targeted pending run is pending'
);

-- Claim it without claimed_by_device
UPDATE public.run_requests
SET status = 'claimed'
WHERE id = '77777777-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

-- Should be delivered (no target means any claim is valid)
SELECT test_ctx.assert_true(
  'non_targeted_delivered',
  public.get_run_delivery_status('77777777-aaaa-aaaa-aaaa-aaaaaaaaaaaa') = 'delivered',
  'Non-targeted claimed run shows as delivered'
);

-- ---------------------------------------------------------------------------
-- Print summary
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE ''; RAISE NOTICE '========== TEST SUMMARY =========='; END $$;

SELECT 
  test_name,
  CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS result,
  message
FROM test_ctx.results
ORDER BY test_name;

SELECT 
  COUNT(*) FILTER (WHERE passed) AS passed,
  COUNT(*) FILTER (WHERE NOT passed) AS failed,
  COUNT(*) AS total
FROM test_ctx.results;

-- Fail if any tests failed
DO $$
DECLARE
  v_failed int;
BEGIN
  SELECT COUNT(*) INTO v_failed FROM test_ctx.results WHERE NOT passed;
  IF v_failed > 0 THEN
    RAISE EXCEPTION '% tests failed', v_failed;
  END IF;
  RAISE NOTICE 'All tests passed!';
END $$;
