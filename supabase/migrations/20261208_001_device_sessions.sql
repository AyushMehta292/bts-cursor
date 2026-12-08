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

-- No DELETE policy on purpose: clients must not be able to delete device
-- sessions. Deleting a revoked row would remove the record the revoke check
-- looks up (and ON DELETE SET NULL would clear target_device_id on runs, so a
-- targeted run would become claimable by any device). Revoke by setting
-- revoked_at instead. Rows are removed only when the user account is deleted
-- (ON DELETE CASCADE) or by prune_expired_device_sessions() (admin only).
DROP POLICY IF EXISTS "device_sessions_delete_own" ON public.device_sessions;

-- ---------------------------------------------------------------------------
-- Add device targeting to run_requests
-- NULL target_device_id means "any device" (legacy behavior)
-- claimed_by_device tracks which device claimed the run
-- ---------------------------------------------------------------------------
ALTER TABLE public.run_requests
  ADD COLUMN IF NOT EXISTS target_device_id uuid REFERENCES public.device_sessions (id) ON DELETE SET NULL;

ALTER TABLE public.run_requests
  ADD COLUMN IF NOT EXISTS claimed_by_device uuid REFERENCES public.device_sessions (id) ON DELETE SET NULL;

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
SET search_path = public, pg_temp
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
SET search_path = public, pg_temp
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
SET search_path = public, pg_temp
AS $$
DECLARE
  v_session device_sessions%ROWTYPE;
  v_now timestamptz := now();
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN false;
  END IF;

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
-- Function to prune expired sessions (admin / cron only)
-- Only deletes sessions that are NOT revoked and are past their expiry, and
-- that no run_requests row references. Revoked rows are kept so the revoke
-- stays in effect and keeps blocking the device. Returns the number of deleted
-- rows.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.prune_expired_device_sessions()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count integer;
BEGIN
  WITH deleted AS (
    DELETE FROM device_sessions ds
    WHERE ds.revoked_at IS NULL
      AND device_session_effective_expires_at(ds.expires_at, ds.created_at) < now()
      -- Keep sessions that a run still points at: the FKs are ON DELETE SET NULL,
      -- so deleting one would turn a run targeted at that device into "any device".
      AND NOT EXISTS (
        SELECT 1 FROM run_requests rr
        WHERE rr.target_device_id = ds.id
           OR rr.claimed_by_device = ds.id
      )
    RETURNING ds.id
  )
  SELECT count(*) INTO v_count FROM deleted;
  
  RETURN v_count;
END;
$$;

-- ---------------------------------------------------------------------------
-- Trigger to enforce targeted run claims
-- If a run has target_device_id set, only that device can claim it.
-- Old extensions (without claimed_by_device) will fail to claim targeted runs.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.enforce_targeted_run_claim()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  -- Only check when transitioning from pending to claimed
  IF OLD.status = 'pending' AND NEW.status = 'claimed' THEN
    -- If run is targeted to a specific device
    IF OLD.target_device_id IS NOT NULL THEN
      -- claimed_by_device must match target_device_id
      IF NEW.claimed_by_device IS NULL OR NEW.claimed_by_device != OLD.target_device_id THEN
        RAISE EXCEPTION 'Targeted run can only be claimed by its target device'
          USING ERRCODE = 'check_violation';
      END IF;
      
      -- Check the claiming device is not revoked
      IF EXISTS (
        SELECT 1 FROM device_sessions
        WHERE id = NEW.claimed_by_device
          AND revoked_at IS NOT NULL
      ) THEN
        RAISE EXCEPTION 'Revoked device cannot claim runs'
          USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  END IF;
  
  -- Block revoked devices from any run_request updates
  IF NEW.claimed_by_device IS NOT NULL AND EXISTS (
    SELECT 1 FROM device_sessions
    WHERE id = NEW.claimed_by_device
      AND revoked_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Revoked device cannot update runs'
      USING ERRCODE = 'check_violation';
  END IF;
  
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS run_requests_enforce_targeted_claim ON public.run_requests;
CREATE TRIGGER run_requests_enforce_targeted_claim
  BEFORE UPDATE ON public.run_requests
  FOR EACH ROW EXECUTE FUNCTION public.enforce_targeted_run_claim();

-- ---------------------------------------------------------------------------
-- Function to acknowledge a run was delivered to its target device
-- Increments ack_seq on the device session and sets it on the run
-- Returns the new ack_seq or NULL if the run wasn't for this device
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.acknowledge_run_delivery(
  p_run_id uuid,
  p_device_session_id uuid
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_run run_requests%ROWTYPE;
  v_device device_sessions%ROWTYPE;
  v_new_ack_seq bigint;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN NULL;
  END IF;

  -- Get the run
  SELECT * INTO v_run
  FROM run_requests
  WHERE id = p_run_id
    AND user_id = auth.uid();
  
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  
  -- Check if this is the right device
  IF v_run.claimed_by_device != p_device_session_id THEN
    RETURN NULL;
  END IF;
  
  -- Get the device session
  SELECT * INTO v_device
  FROM device_sessions
  WHERE id = p_device_session_id
    AND user_id = auth.uid();
  
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  
  -- Increment ack_seq
  v_new_ack_seq := v_device.ack_seq + 1;
  
  UPDATE device_sessions
  SET ack_seq = v_new_ack_seq
  WHERE id = p_device_session_id;
  
  UPDATE run_requests
  SET ack_seq = v_new_ack_seq
  WHERE id = p_run_id;
  
  RETURN v_new_ack_seq;
END;
$$;

-- ---------------------------------------------------------------------------
-- Function to check run delivery status
-- Returns 'delivered' if claimed by target, 'expired' if past timeout, 'pending' otherwise
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_run_delivery_status(
  p_run_id uuid,
  p_timeout_seconds integer DEFAULT 30
)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_run run_requests%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT * INTO v_run
  FROM run_requests
  WHERE id = p_run_id
    AND user_id = auth.uid();
  
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  
  -- If run was claimed
  IF v_run.status IN ('claimed', 'running', 'paused', 'completed', 'cancelled', 'failed') THEN
    -- If targeted and claimed by the right device
    IF v_run.target_device_id IS NULL OR v_run.claimed_by_device = v_run.target_device_id THEN
      RETURN 'delivered';
    END IF;
  END IF;
  
  -- If still pending and past timeout
  IF v_run.status = 'pending' AND v_run.created_at < now() - (p_timeout_seconds || ' seconds')::interval THEN
    RETURN 'expired';
  END IF;
  
  RETURN 'pending';
END;
$$;

-- ---------------------------------------------------------------------------
-- Keep a revocation permanent
-- A client can UPDATE its own device_sessions rows (rename, revoke), so
-- without this a revoked device could clear its own revoked_at and come back.
-- Once revoked_at is set it cannot be cleared or moved.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.device_sessions_keep_revocation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF OLD.revoked_at IS NOT NULL AND NEW.revoked_at IS DISTINCT FROM OLD.revoked_at THEN
    RAISE EXCEPTION 'A revoked device session cannot be un-revoked'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS device_sessions_keep_revocation ON public.device_sessions;
CREATE TRIGGER device_sessions_keep_revocation
  BEFORE UPDATE ON public.device_sessions
  FOR EACH ROW EXECUTE FUNCTION public.device_sessions_keep_revocation();

-- ---------------------------------------------------------------------------
-- Execute privileges
-- Postgres grants EXECUTE on new functions to PUBLIC by default, and in
-- Supabase anon/authenticated inherit it. Lock the functions down:
--   * prune_expired_device_sessions: admin only (not PUBLIC/anon/authenticated)
--   * client RPCs: authenticated only (plus service_role for server use)
--   * trigger functions: not callable directly by clients
-- Written so it also works on a plain Postgres without Supabase roles.
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.prune_expired_device_sessions() FROM PUBLIC;

REVOKE ALL ON FUNCTION public.device_session_heartbeat(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.acknowledge_run_delivery(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_run_delivery_status(uuid, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.enforce_targeted_run_claim() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.device_sessions_keep_revocation() FROM PUBLIC;

DO $$
DECLARE
  v_client_fns text[] := ARRAY[
    'public.device_session_heartbeat(uuid)',
    'public.acknowledge_run_delivery(uuid, uuid)',
    'public.get_run_delivery_status(uuid, integer)'
  ];
  v_fn text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.prune_expired_device_sessions() FROM anon';
    FOREACH v_fn IN ARRAY v_client_fns LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM anon', v_fn);
    END LOOP;
    EXECUTE 'REVOKE ALL ON FUNCTION public.enforce_targeted_run_claim() FROM anon';
    EXECUTE 'REVOKE ALL ON FUNCTION public.device_sessions_keep_revocation() FROM anon';
  END IF;

  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.prune_expired_device_sessions() FROM authenticated';
    FOREACH v_fn IN ARRAY v_client_fns LOOP
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', v_fn);
    END LOOP;
  END IF;

  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.prune_expired_device_sessions() TO service_role';
    FOREACH v_fn IN ARRAY v_client_fns LOOP
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', v_fn);
    END LOOP;
  END IF;
END;
$$;
