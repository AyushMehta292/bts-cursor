"use client";

import { useEffect, useState, useMemo } from "react";
import { createClient } from "@/lib/supabase/client";
import type { RunRequest, DeviceSession } from "@/lib/types";

export type DeliveryState = "waiting" | "delivered" | "expired" | "unknown";

interface DeliveryStatusResult {
  state: DeliveryState;
  targetDeviceName: string | null;
  loading: boolean;
  isLegacyMode: boolean;
}

const DELIVERY_TIMEOUT_SECONDS = 30;

export function useDeliveryStatus(
  run: RunRequest | null,
  devices: DeviceSession[]
): DeliveryStatusResult {
  const [polledState, setPolledState] = useState<DeliveryState>("unknown");
  const [loading, setLoading] = useState(false);
  const [isLegacyMode, setIsLegacyMode] = useState(false);

  const targetDevice = run?.target_device_id
    ? devices.find((d) => d.id === run.target_device_id)
    : null;

  const shouldPoll = run?.status === "pending" && !!run?.target_device_id;

  const derivedState = useMemo((): DeliveryState => {
    if (!run) return "unknown";
    if (run.status === "claimed" || run.status === "running") return "delivered";
    if (run.status !== "pending" || !run.target_device_id) return "unknown";
    return polledState;
  }, [run, polledState]);

  useEffect(() => {
    if (!shouldPoll || !run) {
      return;
    }

    let cancelled = false;
    const supabase = createClient();

    async function checkDeliveryStatus() {
      if (cancelled || !run) return;
      setLoading(true);

      try {
        const { data, error } = await supabase.rpc("get_run_delivery_status", {
          p_run_id: run.id,
          p_timeout_seconds: DELIVERY_TIMEOUT_SECONDS,
        });

        if (cancelled) return;

        if (error) {
          if (error.code === "42883" || error.message?.includes("does not exist")) {
            setIsLegacyMode(true);
            setPolledState("unknown");
            return;
          }
          console.error("Delivery status error:", error);
          setPolledState("unknown");
          return;
        }

        switch (data) {
          case "delivered":
            setPolledState("delivered");
            break;
          case "expired":
            setPolledState("expired");
            break;
          case "pending":
            setPolledState("waiting");
            break;
          default:
            setPolledState("unknown");
        }
      } catch (err) {
        if (!cancelled) {
          console.error("Delivery status check failed:", err);
          setPolledState("unknown");
        }
      } finally {
        if (!cancelled) {
          setLoading(false);
        }
      }
    }

    checkDeliveryStatus();
    const interval = setInterval(checkDeliveryStatus, 2000);

    return () => {
      cancelled = true;
      clearInterval(interval);
    };
  }, [shouldPoll, run]);

  return {
    state: derivedState,
    targetDeviceName: targetDevice?.device_name ?? null,
    loading,
    isLegacyMode,
  };
}
