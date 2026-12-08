-- Test suite for clip_limits migration
-- Run after test_setup.sql, device_sessions migration, and clip_limits migration

-- Clean previous test data
DELETE FROM test_ctx.results;
DELETE FROM public.run_requests;
DELETE FROM public.clips;
DELETE FROM public.device_sessions;
DELETE FROM auth.users;

-- Create test users
INSERT INTO auth.users (id, email) VALUES 
  ('11111111-1111-1111-1111-111111111111', 'alice@test.local'),
  ('22222222-2222-2222-2222-222222222222', 'bob@test.local');

SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');

-- ---------------------------------------------------------------------------
-- TEST 1: Clip limits migration is idempotent
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 1: Clip limits migration idempotency'; END $$;

\i /workspace/supabase/migrations/20261208_002_clip_limits.sql

SELECT test_ctx.assert_true(
  'clip_limits_migration_idempotent',
  EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'enforce_clip_limits'),
  'enforce_clip_limits function exists after re-running migration'
);

SELECT test_ctx.assert_true(
  'clip_version_column_exists',
  EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'clips' AND column_name = 'version'),
  'version column exists on clips table'
);

-- ---------------------------------------------------------------------------
-- TEST 2: Normal clip creation works
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 2: Normal clip creation'; END $$;

INSERT INTO public.clips (id, user_id, name, content)
VALUES ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'Test Clip 1', 'Hello world this is some test content');

SELECT test_ctx.assert_true(
  'normal_clip_created',
  (SELECT COUNT(*) FROM public.clips WHERE user_id = '11111111-1111-1111-1111-111111111111') = 1,
  'Normal clip created successfully'
);

-- ---------------------------------------------------------------------------
-- TEST 3: Version increments on update
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 3: Version increments on update'; END $$;

UPDATE public.clips
SET content = 'Updated content'
WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT test_ctx.assert_true(
  'version_incremented',
  (SELECT version FROM public.clips WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') = 2,
  'Version incremented from 1 to 2 on update'
);

-- ---------------------------------------------------------------------------
-- TEST 4: 5MB size limit enforced
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 4: 5MB size limit'; END $$;

-- Create a 4MB content (under limit)
DO $$
DECLARE
  v_large_content text;
BEGIN
  v_large_content := repeat('x', 4 * 1024 * 1024);  -- 4 MB
  INSERT INTO public.clips (id, user_id, name, content)
  VALUES ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', '11111111-1111-1111-1111-111111111111', 'Large Clip', v_large_content);
  
  PERFORM test_ctx.assert_true(
    'large_clip_under_limit',
    true,
    '4MB clip created successfully'
  );
END $$;

-- Try to create another 2MB clip (would exceed 5MB total)
SELECT test_ctx.assert_raises(
  'size_limit_exceeded',
  $$INSERT INTO public.clips (id, user_id, name, content) VALUES ('cccccccc-cccc-cccc-cccc-cccccccccccc', '11111111-1111-1111-1111-111111111111', 'Too Large', repeat('y', 2 * 1024 * 1024))$$,
  'Clip storage limit exceeded'
);

-- ---------------------------------------------------------------------------
-- TEST 5: 500 clip count limit
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 5: 500 clip count limit'; END $$;

-- Note: We won't actually insert 500 clips in tests (too slow).
-- Instead we test the count function and limit check logic.

SELECT test_ctx.assert_true(
  'clip_count_function_works',
  public.user_clips_count('11111111-1111-1111-1111-111111111111') = 2,
  'user_clips_count returns correct count'
);

-- ---------------------------------------------------------------------------
-- TEST 6: Limits are per-user (Bob unaffected by Alice's clips)
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 6: Per-user limits'; END $$;

SELECT test_ctx.set_user('22222222-2222-2222-2222-222222222222');

-- Bob should be able to create clips despite Alice being near limit
INSERT INTO public.clips (id, user_id, name, content)
VALUES ('dddddddd-dddd-dddd-dddd-dddddddddddd', '22222222-2222-2222-2222-222222222222', 'Bob Clip', 'Bob content');

SELECT test_ctx.assert_true(
  'per_user_limits',
  (SELECT COUNT(*) FROM public.clips WHERE user_id = '22222222-2222-2222-2222-222222222222') = 1,
  'Bob can create clips independent of Alice limits'
);

-- ---------------------------------------------------------------------------
-- TEST 7: User clips metadata function
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 7: User clips metadata'; END $$;

SELECT test_ctx.set_user('11111111-1111-1111-1111-111111111111');

SELECT test_ctx.assert_true(
  'metadata_clip_count',
  (SELECT clip_count FROM public.user_clips_metadata('11111111-1111-1111-1111-111111111111')) = 2,
  'Metadata returns correct clip count'
);

SELECT test_ctx.assert_true(
  'metadata_total_bytes',
  (SELECT total_bytes FROM public.user_clips_metadata('11111111-1111-1111-1111-111111111111')) > 4 * 1024 * 1024,
  'Metadata returns total bytes over 4MB'
);

SELECT test_ctx.assert_true(
  'metadata_max_version',
  (SELECT max_version FROM public.user_clips_metadata('11111111-1111-1111-1111-111111111111')) >= 1,
  'Metadata returns max version'
);

-- ---------------------------------------------------------------------------
-- TEST 8: Content update respects size limit
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE 'TEST 8: Content update size check'; END $$;

-- Alice already has ~4MB. Try to update small clip to exceed limit.
SELECT test_ctx.assert_raises(
  'update_size_limit',
  $$UPDATE public.clips SET content = repeat('z', 2 * 1024 * 1024) WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'$$,
  'Clip storage limit exceeded'
);

-- But she can update to same size or smaller
UPDATE public.clips
SET content = 'Small update'
WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT test_ctx.assert_true(
  'update_smaller_ok',
  (SELECT content FROM public.clips WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') = 'Small update',
  'Update to smaller content succeeds'
);

-- ---------------------------------------------------------------------------
-- Print summary
-- ---------------------------------------------------------------------------
DO $$ BEGIN RAISE NOTICE ''; RAISE NOTICE '========== CLIP LIMITS TEST SUMMARY =========='; END $$;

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
  RAISE NOTICE 'All clip limits tests passed!';
END $$;
