-- Test setup: mock the Supabase environment (auth schema, etc.)
-- This allows testing migrations locally without a full Supabase instance

-- Create auth schema to simulate Supabase auth
CREATE SCHEMA IF NOT EXISTS auth;

-- Mock auth.users table
CREATE TABLE IF NOT EXISTS auth.users (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email text,
  created_at timestamptz DEFAULT now()
);

-- Variable to hold current test user
CREATE SCHEMA IF NOT EXISTS test_ctx;
CREATE TABLE IF NOT EXISTS test_ctx.current_user_id (user_id uuid);

-- Mock auth.uid() function
CREATE OR REPLACE FUNCTION auth.uid()
RETURNS uuid
LANGUAGE sql
STABLE
AS $$
  SELECT user_id FROM test_ctx.current_user_id LIMIT 1;
$$;

-- Helper to set current user for tests
CREATE OR REPLACE FUNCTION test_ctx.set_user(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  DELETE FROM test_ctx.current_user_id;
  INSERT INTO test_ctx.current_user_id (user_id) VALUES (p_user_id);
END;
$$;

-- Helper to clear current user
CREATE OR REPLACE FUNCTION test_ctx.clear_user()
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  DELETE FROM test_ctx.current_user_id;
END;
$$;

-- Create prerequisite run_requests table with minimal structure
CREATE TABLE IF NOT EXISTS public.run_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
  clip_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  progress_index int NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  claimed_at timestamptz,
  completed_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.run_requests ENABLE ROW LEVEL SECURITY;

-- Basic RLS for run_requests
DROP POLICY IF EXISTS "run_requests_select_own" ON public.run_requests;
CREATE POLICY "run_requests_select_own"
  ON public.run_requests FOR SELECT
  USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "run_requests_insert_own" ON public.run_requests;
CREATE POLICY "run_requests_insert_own"
  ON public.run_requests FOR INSERT
  WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "run_requests_update_own" ON public.run_requests;
CREATE POLICY "run_requests_update_own"
  ON public.run_requests FOR UPDATE
  USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "run_requests_delete_own" ON public.run_requests;
CREATE POLICY "run_requests_delete_own"
  ON public.run_requests FOR DELETE
  USING (auth.uid() = user_id);

-- Create prerequisite clips table with minimal structure
CREATE TABLE IF NOT EXISTS public.clips (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
  name text NOT NULL,
  content text NOT NULL DEFAULT '',
  min_wpm int NOT NULL DEFAULT 60,
  max_wpm int NOT NULL DEFAULT 120,
  mistakes_enabled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.clips ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "clips_select_own" ON public.clips;
CREATE POLICY "clips_select_own"
  ON public.clips FOR SELECT
  USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "clips_insert_own" ON public.clips;
CREATE POLICY "clips_insert_own"
  ON public.clips FOR INSERT
  WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "clips_update_own" ON public.clips;
CREATE POLICY "clips_update_own"
  ON public.clips FOR UPDATE
  USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "clips_delete_own" ON public.clips;
CREATE POLICY "clips_delete_own"
  ON public.clips FOR DELETE
  USING (auth.uid() = user_id);

-- Success message
DO $$ BEGIN RAISE NOTICE 'Test setup complete'; END $$;
