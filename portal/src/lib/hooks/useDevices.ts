"use client";

import { useState, useEffect, useCallback } from "react";
import { createClient } from "@/lib/supabase/client";
import type { DeviceSession } from "@/lib/types";
import { isDeviceOnline } from "@/lib/types";

export function useDevices() {
  const [devices, setDevices] = useState<DeviceSession[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tableExists, setTableExists] = useState<boolean | null>(null);

  const loadDevices = useCallback(async () => {
    const supabase = createClient();
    const { data, error: fetchError } = await supabase
      .from("device_sessions")
      .select("*")
      .is("revoked_at", null)
      .order("last_seen_at", { ascending: false });

    if (fetchError) {
      if (fetchError.code === "42P01" || fetchError.message?.includes("does not exist")) {
        setTableExists(false);
        setError(null);
      } else {
        setError(fetchError.message);
      }
    } else {
      setTableExists(true);
      setDevices((data as DeviceSession[]) ?? []);
      setError(null);
    }
    setLoading(false);
  }, []);

  useEffect(() => {
    let cancelled = false;
    
    async function fetchDevices() {
      const supabase = createClient();
      const { data, error: fetchError } = await supabase
        .from("device_sessions")
        .select("*")
        .is("revoked_at", null)
        .order("last_seen_at", { ascending: false });

      if (cancelled) return;
      
      if (fetchError) {
        if (fetchError.code === "42P01" || fetchError.message?.includes("does not exist")) {
          setTableExists(false);
          setError(null);
        } else {
          setError(fetchError.message);
        }
      } else {
        setTableExists(true);
        setDevices((data as DeviceSession[]) ?? []);
        setError(null);
      }
      setLoading(false);
    }
    
    fetchDevices();
    const interval = setInterval(fetchDevices, 30000);
    
    return () => {
      cancelled = true;
      clearInterval(interval);
    };
  }, []);

  const onlineDevices = devices.filter(isDeviceOnline);
  const hasOnlineDevice = tableExists === false ? true : onlineDevices.length > 0;
  const defaultDevice = onlineDevices[0] ?? null;
  const isLegacyMode = tableExists === false;

  const renameDevice = useCallback(async (deviceId: string, newName: string) => {
    const supabase = createClient();
    const { error: updateError } = await supabase
      .from("device_sessions")
      .update({ device_name: newName })
      .eq("id", deviceId);
    
    if (updateError) throw new Error(updateError.message);
    await loadDevices();
  }, [loadDevices]);

  const revokeDevice = useCallback(async (deviceId: string) => {
    const supabase = createClient();
    const { error: updateError } = await supabase
      .from("device_sessions")
      .update({ revoked_at: new Date().toISOString() })
      .eq("id", deviceId);
    
    if (updateError) throw new Error(updateError.message);
    await loadDevices();
  }, [loadDevices]);

  const revokeAllDevices = useCallback(async () => {
    const supabase = createClient();
    const { data: { user } } = await supabase.auth.getUser();
    if (!user) throw new Error("Not signed in");

    const { error: updateError } = await supabase
      .from("device_sessions")
      .update({ revoked_at: new Date().toISOString() })
      .eq("user_id", user.id)
      .is("revoked_at", null);
    
    if (updateError) throw new Error(updateError.message);
    
    await supabase.auth.signOut({ scope: "global" });
    await loadDevices();
  }, [loadDevices]);

  return {
    devices,
    onlineDevices,
    hasOnlineDevice,
    defaultDevice,
    loading,
    error,
    isLegacyMode,
    tableExists,
    loadDevices,
    renameDevice,
    revokeDevice,
    revokeAllDevices,
  };
}
