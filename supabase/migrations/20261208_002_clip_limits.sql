-- Migration: Per-User Clip Limits
-- Enforces 500 clips max and 5MB total clip text per user.
-- Additive and backward compatible.

-- ---------------------------------------------------------------------------
-- Function to calculate total clip text size for a user
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.user_clips_total_bytes(p_user_id uuid)
RETURNS bigint
LANGUAGE sql
SET search_path = public, pg_temp
STABLE
AS $$
  SELECT COALESCE(SUM(octet_length(content)), 0)::bigint
  FROM public.clips
  WHERE user_id = p_user_id;
$$;

-- ---------------------------------------------------------------------------
-- Function to count clips for a user
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.user_clips_count(p_user_id uuid)
RETURNS integer
LANGUAGE sql
SET search_path = public, pg_temp
STABLE
AS $$
  SELECT COUNT(*)::integer
  FROM public.clips
  WHERE user_id = p_user_id;
$$;

-- ---------------------------------------------------------------------------
-- Trigger function to enforce clip limits on INSERT
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.enforce_clip_limits()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_max_clips integer := 500;
  v_max_bytes bigint := 5 * 1024 * 1024; -- 5 MB
  v_current_count integer;
  v_current_bytes bigint;
  v_new_bytes bigint;
BEGIN
  -- Get current counts
  SELECT user_clips_count(NEW.user_id) INTO v_current_count;
  SELECT user_clips_total_bytes(NEW.user_id) INTO v_current_bytes;
  v_new_bytes := octet_length(NEW.content);
  
  -- For updates, subtract the old content size
  IF TG_OP = 'UPDATE' THEN
    v_current_bytes := v_current_bytes - octet_length(OLD.content);
  END IF;
  
  -- Check clip count limit (only on INSERT)
  IF TG_OP = 'INSERT' AND v_current_count >= v_max_clips THEN
    RAISE EXCEPTION 'Clip limit exceeded: maximum % clips per user', v_max_clips
      USING ERRCODE = 'check_violation';
  END IF;
  
  -- Check total size limit
  IF v_current_bytes + v_new_bytes > v_max_bytes THEN
    RAISE EXCEPTION 'Clip storage limit exceeded: maximum % bytes per user', v_max_bytes
      USING ERRCODE = 'check_violation';
  END IF;
  
  RETURN NEW;
END;
$$;

-- Create trigger for INSERT
DROP TRIGGER IF EXISTS clips_enforce_limits_insert ON public.clips;
CREATE TRIGGER clips_enforce_limits_insert
  BEFORE INSERT ON public.clips
  FOR EACH ROW EXECUTE FUNCTION public.enforce_clip_limits();

-- Create trigger for UPDATE (only checks size, not count)
DROP TRIGGER IF EXISTS clips_enforce_limits_update ON public.clips;
CREATE TRIGGER clips_enforce_limits_update
  BEFORE UPDATE OF content ON public.clips
  FOR EACH ROW EXECUTE FUNCTION public.enforce_clip_limits();

-- ---------------------------------------------------------------------------
-- Add version column to clips for change detection (etag alternative)
-- ---------------------------------------------------------------------------
ALTER TABLE public.clips
  ADD COLUMN IF NOT EXISTS version bigint NOT NULL DEFAULT 1;

-- Increment version on update
CREATE OR REPLACE FUNCTION public.increment_clip_version()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.version := OLD.version + 1;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS clips_increment_version ON public.clips;
CREATE TRIGGER clips_increment_version
  BEFORE UPDATE ON public.clips
  FOR EACH ROW EXECUTE FUNCTION public.increment_clip_version();

-- ---------------------------------------------------------------------------
-- User clips metadata view for efficient change detection
-- Returns the max version and updated_at across all clips for a user
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.user_clips_metadata(p_user_id uuid)
RETURNS TABLE (
  clip_count integer,
  total_bytes bigint,
  max_version bigint,
  last_updated timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  -- SECURITY DEFINER bypasses RLS, so only return the caller's own metadata.
  -- Returns no rows for anonymous callers or when asking about another user.
  IF auth.uid() IS NULL OR p_user_id IS DISTINCT FROM auth.uid() THEN
    RETURN;
  END IF;

  RETURN QUERY
  SELECT 
    COUNT(*)::integer AS clip_count,
    COALESCE(SUM(octet_length(content)), 0)::bigint AS total_bytes,
    COALESCE(MAX(version), 0)::bigint AS max_version,
    MAX(c.updated_at) AS last_updated
  FROM clips c
  WHERE c.user_id = auth.uid();
END;
$$;

-- ---------------------------------------------------------------------------
-- Execute privileges (see 001 for rationale).
-- The helper functions below are SECURITY INVOKER, but they take an arbitrary
-- user id, so keep them away from anon as well.
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.user_clips_metadata(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.user_clips_total_bytes(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.user_clips_count(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.enforce_clip_limits() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.increment_clip_version() FROM PUBLIC;

DO $$
DECLARE
  v_fns text[] := ARRAY[
    'public.user_clips_metadata(uuid)',
    'public.user_clips_total_bytes(uuid)',
    'public.user_clips_count(uuid)'
  ];
  v_fn text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    FOREACH v_fn IN ARRAY v_fns LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM anon', v_fn);
    END LOOP;
    EXECUTE 'REVOKE ALL ON FUNCTION public.enforce_clip_limits() FROM anon';
    EXECUTE 'REVOKE ALL ON FUNCTION public.increment_clip_version() FROM anon';
  END IF;

  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    FOREACH v_fn IN ARRAY v_fns LOOP
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', v_fn);
    END LOOP;
  END IF;

  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    FOREACH v_fn IN ARRAY v_fns LOOP
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', v_fn);
    END LOOP;
  END IF;
END;
$$;
