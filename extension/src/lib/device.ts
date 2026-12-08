import { getSupabase } from "./supabase";
import type { DeviceSession } from "./types";

const DEVICE_ID_KEY = "bypass_device_id";
const DEVICE_SESSION_KEY = "bypass_device_session";

let cachedDeviceId: string | null = null;

export async function getDeviceId(): Promise<string> {
  if (cachedDeviceId) return cachedDeviceId;
  
  const result = await chrome.storage.local.get(DEVICE_ID_KEY);
  if (result[DEVICE_ID_KEY]) {
    cachedDeviceId = result[DEVICE_ID_KEY] as string;
    return cachedDeviceId;
  }
  
  cachedDeviceId = crypto.randomUUID();
  await chrome.storage.local.set({ [DEVICE_ID_KEY]: cachedDeviceId });
  return cachedDeviceId;
}

function getDefaultDeviceName(): string {
  const userAgent = navigator.userAgent;
  
  let browser = "Browser";
  if (userAgent.includes("Edg/")) browser = "Edge";
  else if (userAgent.includes("Chrome/")) browser = "Chrome";
  else if (userAgent.includes("Firefox/")) browser = "Firefox";
  else if (userAgent.includes("Safari/")) browser = "Safari";
  
  let os = "Unknown OS";
  if (userAgent.includes("Windows")) os = "Windows";
  else if (userAgent.includes("Mac OS")) os = "macOS";
  else if (userAgent.includes("Linux")) os = "Linux";
  else if (userAgent.includes("Android")) os = "Android";
  else if (userAgent.includes("iPhone") || userAgent.includes("iPad")) os = "iOS";
  
  return `${browser} on ${os}`;
}

export async function getStoredSession(): Promise<DeviceSession | null> {
  const result = await chrome.storage.local.get(DEVICE_SESSION_KEY);
  return (result[DEVICE_SESSION_KEY] as DeviceSession | undefined) ?? null;
}

async function setStoredSession(session: DeviceSession | null): Promise<void> {
  if (session) {
    await chrome.storage.local.set({ [DEVICE_SESSION_KEY]: session });
  } else {
    await chrome.storage.local.remove(DEVICE_SESSION_KEY);
  }
}

export async function registerDevice(userId: string): Promise<DeviceSession | null> {
  const supabase = getSupabase();
  const deviceId = await getDeviceId();
  const deviceName = getDefaultDeviceName();
  
  const { data: existing } = await supabase
    .from("device_sessions")
    .select("*")
    .eq("user_id", userId)
    .eq("device_id", deviceId)
    .is("revoked_at", null)
    .maybeSingle();
  
  if (existing) {
    const session = existing as DeviceSession;
    await setStoredSession(session);
    return session;
  }
  
  const now = new Date();
  const expiresAt = new Date(now.getTime() + 30 * 24 * 60 * 60 * 1000);
  
  const { data: newSession, error } = await supabase
    .from("device_sessions")
    .insert({
      user_id: userId,
      device_id: deviceId,
      device_name: deviceName,
      expires_at: expiresAt.toISOString(),
    })
    .select("*")
    .single();
  
  if (error || !newSession) {
    console.error("Failed to register device:", error);
    return null;
  }
  
  const session = newSession as DeviceSession;
  await setStoredSession(session);
  return session;
}

export async function sendHeartbeat(): Promise<boolean> {
  const session = await getStoredSession();
  if (!session) return false;
  
  const supabase = getSupabase();
  
  const { data, error } = await supabase.rpc("device_session_heartbeat", {
    p_session_id: session.id,
  });
  
  if (error) {
    console.error("Heartbeat error:", error);
    return false;
  }
  
  return data === true;
}

export async function checkSessionValid(): Promise<boolean> {
  const session = await getStoredSession();
  if (!session) return false;
  
  if (session.revoked_at) return false;
  
  const expiresAt = session.expires_at 
    ? new Date(session.expires_at) 
    : new Date(new Date(session.created_at).getTime() + 30 * 24 * 60 * 60 * 1000);
  
  if (expiresAt <= new Date()) return false;
  
  const supabase = getSupabase();
  const { data: freshSession, error } = await supabase
    .from("device_sessions")
    .select("*")
    .eq("id", session.id)
    .maybeSingle();
  
  if (error || !freshSession) return false;
  
  const fresh = freshSession as DeviceSession;
  if (fresh.revoked_at) {
    await setStoredSession(null);
    return false;
  }
  
  await setStoredSession(fresh);
  return true;
}

export async function clearDeviceSession(): Promise<void> {
  await setStoredSession(null);
}

export async function getSessionId(): Promise<string | null> {
  const session = await getStoredSession();
  return session?.id ?? null;
}
