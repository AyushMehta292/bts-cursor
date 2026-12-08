"use client";

import { useState, useEffect, useRef } from "react";
import type { DeviceSession } from "@/lib/types";
import { isDeviceOnline, formatLastSeen } from "@/lib/types";

type Props = {
  devices: DeviceSession[];
  selectedDeviceId: string | null;
  onSelect: (deviceId: string | null) => void;
  disabled?: boolean;
  placeholder?: string;
};

export function DevicePicker({ devices, selectedDeviceId, onSelect, disabled, placeholder }: Props) {
  const [open, setOpen] = useState(false);
  const ref = useRef<HTMLDivElement>(null);

  const onlineDevices = devices.filter(isDeviceOnline);
  const selectedDevice = devices.find((d) => d.id === selectedDeviceId);

  useEffect(() => {
    function handleClickOutside(event: MouseEvent) {
      if (ref.current && !ref.current.contains(event.target as Node)) {
        setOpen(false);
      }
    }
    document.addEventListener("mousedown", handleClickOutside);
    return () => document.removeEventListener("mousedown", handleClickOutside);
  }, []);

  if (onlineDevices.length === 0) {
    return (
      <div className="rounded-md border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-warning">
        No devices online. Sign in to the extension.
      </div>
    );
  }

  return (
    <div ref={ref} className="relative">
      <button
        type="button"
        disabled={disabled}
        onClick={() => setOpen((o) => !o)}
        className="flex w-full items-center justify-between gap-2 rounded-lg border border-border bg-white px-3 py-2 text-left text-sm hover:bg-slate-50 disabled:opacity-60"
      >
        <div className="min-w-0 flex-1">
          {selectedDevice ? (
            <>
              <span className="font-medium">{selectedDevice.device_name}</span>
              <span className="ml-2 text-muted">
                · {formatLastSeen(selectedDevice)}
              </span>
            </>
          ) : (
            <span className="text-muted">{placeholder ?? "Any available device"}</span>
          )}
        </div>
        <svg
          className={`h-4 w-4 text-muted transition-transform ${open ? "rotate-180" : ""}`}
          fill="none"
          viewBox="0 0 24 24"
          stroke="currentColor"
        >
          <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M19 9l-7 7-7-7" />
        </svg>
      </button>

      {open && (
        <div className="absolute left-0 right-0 z-20 mt-1 max-h-60 overflow-auto rounded-lg border border-border bg-white py-1 shadow-lg">
          <button
            type="button"
            onClick={() => {
              onSelect(null);
              setOpen(false);
            }}
            className={`block w-full px-3 py-2 text-left text-sm hover:bg-slate-50 ${
              selectedDeviceId === null ? "bg-slate-100 font-medium" : ""
            }`}
          >
            Any available device
            <span className="ml-2 text-xs text-muted">
              (first to claim wins)
            </span>
          </button>
          
          <div className="my-1 border-t border-border" />
          
          {onlineDevices.map((device) => (
            <button
              key={device.id}
              type="button"
              onClick={() => {
                onSelect(device.id);
                setOpen(false);
              }}
              className={`block w-full px-3 py-2 text-left text-sm hover:bg-slate-50 ${
                selectedDeviceId === device.id ? "bg-slate-100 font-medium" : ""
              }`}
            >
              <div className="flex items-center gap-2">
                <span
                  className="h-2 w-2 rounded-full bg-success"
                  title="Online"
                />
                <span>{device.device_name}</span>
              </div>
              <div className="mt-0.5 pl-4 text-xs text-muted">
                Last seen: {formatLastSeen(device)}
              </div>
            </button>
          ))}
          
          {devices.filter((d) => !isDeviceOnline(d)).length > 0 && (
            <>
              <div className="my-1 border-t border-border" />
              <div className="px-3 py-1 text-xs font-medium text-muted">
                Offline devices
              </div>
              {devices
                .filter((d) => !isDeviceOnline(d))
                .map((device) => (
                  <button
                    key={device.id}
                    type="button"
                    disabled
                    className="block w-full px-3 py-2 text-left text-sm opacity-50"
                  >
                    <div className="flex items-center gap-2">
                      <span className="h-2 w-2 rounded-full bg-slate-400" />
                      <span>{device.device_name}</span>
                    </div>
                    <div className="mt-0.5 pl-4 text-xs text-muted">
                      Last seen: {formatLastSeen(device)}
                    </div>
                  </button>
                ))}
            </>
          )}
        </div>
      )}
    </div>
  );
}
