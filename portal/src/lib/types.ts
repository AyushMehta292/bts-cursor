export type Clip = {
  id: string;
  user_id: string;
  name: string;
  content: string;
  min_wpm: number;
  max_wpm: number;
  mistakes_enabled: boolean;
  created_at: string;
  updated_at: string;
  version: number;
};

export type RunStatus =
  | "pending"
  | "claimed"
  | "running"
  | "paused"
  | "completed"
  | "cancelled"
  | "failed";

export type RunRequest = {
  id: string;
  user_id: string;
  clip_id: string;
  status: RunStatus;
  progress_index: number;
  created_at: string;
  claimed_at: string | null;
  completed_at: string | null;
  updated_at: string;
  target_device_id: string | null;
  claimed_by_device: string | null;
  ack_seq: number | null;
};

export type UserSettings = {
  user_id: string;
  scroll_enabled: boolean;
  scroll_min_pause_ms: number;
  scroll_max_pause_ms: number;
  scroll_min_amount_px: number;
  scroll_max_amount_px: number;
  scroll_min_speed_px_s: number;
  scroll_max_speed_px_s: number;
  updated_at: string;
};

export type DeviceSession = {
  id: string;
  user_id: string;
  device_id: string;
  device_name: string;
  created_at: string;
  last_seen_at: string;
  expires_at: string | null;
  revoked_at: string | null;
  ack_seq: number;
};

export const ACTIVE_RUN_STATUSES: RunStatus[] = [
  "pending",
  "claimed",
  "running",
  "paused",
];

export function isDeviceOnline(device: DeviceSession): boolean {
  if (device.revoked_at) return false;
  
  const lastSeen = new Date(device.last_seen_at);
  const fiveMinutesAgo = new Date(Date.now() - 5 * 60 * 1000);
  
  return lastSeen > fiveMinutesAgo;
}

export function formatLastSeen(device: DeviceSession): string {
  const lastSeen = new Date(device.last_seen_at);
  const now = new Date();
  const diffMs = now.getTime() - lastSeen.getTime();
  const diffMins = Math.floor(diffMs / 60000);
  const diffHours = Math.floor(diffMins / 60);
  const diffDays = Math.floor(diffHours / 24);
  
  if (diffMins < 1) return "Just now";
  if (diffMins < 60) return `${diffMins}m ago`;
  if (diffHours < 24) return `${diffHours}h ago`;
  if (diffDays < 7) return `${diffDays}d ago`;
  return lastSeen.toLocaleDateString();
}
