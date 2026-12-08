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
  try {
    const supabase = getSupabase();
    const deviceId = await getDeviceId();
    const deviceName = getDefaultDeviceName();
    
    const { data: existing, error: existingError } = await supabase
      .from("device_sessions")
      .select("*")
      .eq("user_id", userId)
      .eq("device_id", deviceId)
      .is("revoked_at", null)
      .maybeSingle();
    
    if (existingError) {
      if (existingError.code === "42P01" || existingError.message?.includes("does not exist")) {
        return null;
      }
      console.error("Failed to check existing device:", existingError);
      return null;
    }
    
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
  } catch (err) {
    console.error("Device registration failed (non-fatal):", err);
    return null;
  }
}

export async function sendHeartbeat(): Promise<boolean> {
  try {
    const session = await getStoredSession();
    if (!session) return true;
    
    const supabase = getSupabase();
    
    const { data, error } = await supabase.rpc("device_session_heartbeat", {
      p_session_id: session.id,
    });
    
    if (error) {
      if (error.code === "42883" || error.message?.includes("does not exist")) {
        return true;
      }
      console.error("Heartbeat error:", error);
      return true;
    }
    
    return data === true;
  } catch (err) {
    console.error("Heartbeat failed (non-fatal):", err);
    return true;
  }
}

export async function checkSessionValid(): Promise<boolean> {
  try {
    const session = await getStoredSession();
    if (!session) return true;
    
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
    
    if (error) {
      if (error.code === "42P01" || error.message?.includes("does not exist")) {
        return true;
      }
      return true;
    }
    
    if (!freshSession) return true;
    
    const fresh = freshSession as DeviceSession;
    if (fresh.revoked_at) {
      await setStoredSession(null);
      return false;
    }
    
    await setStoredSession(fresh);
    return true;
  } catch (err) {
    console.error("Session validation failed (non-fatal):", err);
    return true;
  }
}

export async function clearDeviceSession(): Promise<void> {
  await setStoredSession(null);
}

export async function getSessionId(): Promise<string | null> {
  const session = await getStoredSession();
  return session?.id ?? null;
}
