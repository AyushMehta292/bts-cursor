-- Migration: Add device ownership and heartbeat to run_requests
-- This allows the system to track which browser instance owns a run and
-- detect truly orphaned runs (vs runs actively owned by another browser).
--
-- RUN THIS ON SUPABASE:
-- 1. Go to Supabase Dashboard → SQL Editor
-- 2. Paste and run this entire file
-- 3. Verify no errors

-- Add claimed_by_device column to track which browser instance owns the run
ALTER TABLE public.run_requests
  ADD COLUMN IF NOT EXISTS claimed_by_device text;

-- Add heartbeat_at column for explicit heartbeat tracking
-- This is updated periodically by the owning browser, even when paused
ALTER TABLE public.run_requests
  ADD COLUMN IF NOT EXISTS heartbeat_at timestamptz;

-- Create index for efficient orphan detection queries
CREATE INDEX IF NOT EXISTS run_requests_heartbeat_idx
  ON public.run_requests (user_id, status, heartbeat_at)
  WHERE status IN ('running', 'paused', 'claimed');

-- Add comment explaining the columns
COMMENT ON COLUMN public.run_requests.claimed_by_device IS 
  'UUID of the browser instance that claimed this run. Generated per-install and stored in chrome.storage.local.';
COMMENT ON COLUMN public.run_requests.heartbeat_at IS 
  'Last heartbeat from the owning browser. Updated every 10s while run is active (including paused). Used to detect orphaned runs.';
