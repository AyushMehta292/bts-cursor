-- Migration: Device Sessions
-- Adds device_sessions table for per-device extension sessions.
-- Each extension install gets its own session, separate from portal cookie sessions.
-- Additive and backward compatible - no drops or renames.

-- ---------------------------------------------------------------------------
-- device_sessions
--
-- Each row represents a device (extension install) that has logged in.
-- The extension maintains a stable device_id across sign-outs.
-- Sessions expire after 30 days of inactivity (sliding window).
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.device_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
  device_id text NOT NULL,
  device_name text NOT NULL DEFAULT 'Chrome Extension',
  created_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz,
  revoked_at timestamptz,
  ack_seq bigint NOT NULL DEFAULT 0,
  CONSTRAINT device_sessions_device_id_format CHECK (device_id ~ '^[0-9a-f-]{36}$')
);

-- Index for looking up sessions by user
CREATE INDEX IF NOT EXISTS device_sessions_user_id_idx
  ON public.device_sessions (user_id);

-- Index for looking up sessions by device_id (extension lookups)
CREATE INDEX IF NOT EXISTS device_sessions_device_id_idx
  ON public.device_sessions (device_id);

-- Index for finding active sessions (not revoked, not expired)
CREATE INDEX IF NOT EXISTS device_sessions_active_idx
  ON public.device_sessions (user_id, last_seen_at)
  WHERE revoked_at IS NULL;

-- Unique constraint: one active session per device per user
-- (a device can have multiple revoked sessions in history)
CREATE UNIQUE INDEX IF NOT EXISTS device_sessions_user_device_active_idx
  ON public.device_sessions (user_id, device_id)
  WHERE revoked_at IS NULL;

ALTER TABLE public.device_sessions ENABLE ROW LEVEL SECURITY;

-- Users can see their own device sessions
DROP POLICY IF EXISTS "device_sessions_select_own" ON public.device_sessions;
CREATE POLICY "device_sessions_select_own"
  ON public.device_sessions FOR SELECT
  USING (auth.uid() = user_id);

-- Users can insert their own device sessions
DROP POLICY IF EXISTS "device_sessions_insert_own" ON public.device_sessions;
CREATE POLICY "device_sessions_insert_own"
  ON public.device_sessions FOR INSERT
  WITH CHECK (auth.uid() = user_id);

-- Users can update their own device sessions (rename, revoke, heartbeat)
DROP POLICY IF EXISTS "device_sessions_update_own" ON public.device_sessions;
CREATE POLICY "device_sessions_update_own"
  ON public.device_sessions FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- Users can delete their own device sessions
DROP POLICY IF EXISTS "device_sessions_delete_own" ON public.device_sessions;
CREATE POLICY "device_sessions_delete_own"
  ON public.device_sessions FOR DELETE
  USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- Add device targeting to run_requests
-- NULL target_device_id means "any device" (legacy behavior)
-- ---------------------------------------------------------------------------
ALTER TABLE public.run_requests
  ADD COLUMN IF NOT EXISTS target_device_id uuid REFERENCES public.device_sessions (id) ON DELETE SET NULL;

ALTER TABLE public.run_requests
  ADD COLUMN IF NOT EXISTS ack_seq bigint;

-- Index for device-targeted queries
CREATE INDEX IF NOT EXISTS run_requests_target_device_idx
  ON public.run_requests (target_device_id)
  WHERE target_device_id IS NOT NULL;

-- ---------------------------------------------------------------------------
-- Function to compute default expires_at for legacy sessions
-- Treats NULL expires_at as created_at + 30 days
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.device_session_effective_expires_at(
  p_expires_at timestamptz,
  p_created_at timestamptz
)
RETURNS timestamptz
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT COALESCE(p_expires_at, p_created_at + INTERVAL '30 days');
$$;

-- ---------------------------------------------------------------------------
-- Function to check if a device session is active (not expired, not revoked)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_device_session_active(
  p_expires_at timestamptz,
  p_created_at timestamptz,
  p_revoked_at timestamptz
)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT p_revoked_at IS NULL 
    AND public.device_session_effective_expires_at(p_expires_at, p_created_at) > now();
$$;

-- ---------------------------------------------------------------------------
-- Throttled heartbeat function
-- Updates last_seen_at and slides expires_at, but only if more than 1 hour
-- has passed since last update (to reduce write load).
-- Returns true if the session is still valid.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.device_session_heartbeat(
  p_session_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_session device_sessions%ROWTYPE;
  v_now timestamptz := now();
BEGIN
  SELECT * INTO v_session
  FROM device_sessions
  WHERE id = p_session_id
    AND user_id = auth.uid();
  
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  
  -- Check if revoked
  IF v_session.revoked_at IS NOT NULL THEN
    RETURN false;
  END IF;
  
  -- Check if expired
  IF NOT is_device_session_active(v_session.expires_at, v_session.created_at, v_session.revoked_at) THEN
    RETURN false;
  END IF;
  
  -- Only update if more than 1 hour since last seen (throttle writes)
  IF v_session.last_seen_at < v_now - INTERVAL '1 hour' THEN
    UPDATE device_sessions
    SET 
      last_seen_at = v_now,
      expires_at = v_now + INTERVAL '30 days'
    WHERE id = p_session_id;
  END IF;
  
  RETURN true;
END;
$$;

-- ---------------------------------------------------------------------------
-- Function to prune expired sessions (call periodically via cron or manually)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.prune_expired_device_sessions()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_count integer;
BEGIN
  WITH deleted AS (
    DELETE FROM device_sessions
    WHERE revoked_at IS NOT NULL
       OR device_session_effective_expires_at(expires_at, created_at) < now()
    RETURNING id
  )
  SELECT count(*) INTO v_count FROM deleted;
  
  RETURN v_count;
END;
$$;
