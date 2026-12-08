"use client";

import { useState } from "react";
import { useRouter } from "next/navigation";
import { useDevices } from "@/lib/hooks/useDevices";
import type { DeviceSession } from "@/lib/types";
import { isDeviceOnline, formatLastSeen } from "@/lib/types";

function DeviceCard({
  device,
  onRename,
  onRevoke,
}: {
  device: DeviceSession;
  onRename: (id: string, name: string) => Promise<void>;
  onRevoke: (id: string) => Promise<void>;
}) {
  const [editing, setEditing] = useState(false);
  const [name, setName] = useState(device.device_name);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const online = isDeviceOnline(device);

  async function handleSave() {
    if (!name.trim()) return;
    setBusy(true);
    setError(null);
    try {
      await onRename(device.id, name.trim());
      setEditing(false);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  }

  async function handleRevoke() {
    if (!window.confirm(`Revoke device "${device.device_name}"? The extension will be signed out.`)) {
      return;
    }
    setBusy(true);
    setError(null);
    try {
      await onRevoke(device.id);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
      setBusy(false);
    }
  }

  return (
    <div className="rounded-xl border border-border bg-card p-5 shadow-sm">
      <div className="flex items-start justify-between gap-4">
        <div className="min-w-0 flex-1">
          {editing ? (
            <div className="flex items-center gap-2">
              <input
                type="text"
                value={name}
                onChange={(e) => setName(e.target.value)}
                className="flex-1 rounded-md border border-border bg-white px-3 py-1.5 text-sm"
                autoFocus
              />
              <button
                type="button"
                disabled={busy}
                onClick={handleSave}
                className="rounded bg-primary px-3 py-1.5 text-sm font-medium text-white hover:bg-primary-hover disabled:opacity-60"
              >
                Save
              </button>
              <button
                type="button"
                onClick={() => {
                  setEditing(false);
                  setName(device.device_name);
                }}
                className="rounded px-3 py-1.5 text-sm text-muted hover:bg-slate-100"
              >
                Cancel
              </button>
            </div>
          ) : (
            <h3 className="truncate text-lg font-semibold">{device.device_name}</h3>
          )}
          <div className="mt-2 flex flex-wrap items-center gap-3 text-sm">
            <span
              className={`inline-flex items-center gap-1.5 rounded-full px-2 py-0.5 text-xs font-medium ${
                online
                  ? "bg-green-100 text-success"
                  : "bg-slate-100 text-muted"
              }`}
            >
              <span
                className={`h-2 w-2 rounded-full ${
                  online ? "bg-success" : "bg-slate-400"
                }`}
              />
              {online ? "Online" : "Offline"}
            </span>
            <span className="text-muted">
              Last seen: {formatLastSeen(device)}
            </span>
          </div>
          <p className="mt-1 text-xs text-muted">
            Device ID: {device.device_id.slice(0, 8)}…
          </p>
        </div>
        {!editing && (
          <div className="flex gap-2">
            <button
              type="button"
              onClick={() => setEditing(true)}
              className="rounded px-3 py-1.5 text-sm text-muted hover:bg-slate-100"
            >
              Rename
            </button>
            <button
              type="button"
              disabled={busy}
              onClick={handleRevoke}
              className="rounded px-3 py-1.5 text-sm text-danger hover:bg-red-50 disabled:opacity-60"
            >
              Revoke
            </button>
          </div>
        )}
      </div>
      {error && (
        <p className="mt-3 rounded-md bg-red-50 px-3 py-2 text-sm text-danger">
          {error}
        </p>
      )}
    </div>
  );
}

export default function DevicesPage() {
  const router = useRouter();
  const {
    devices,
    onlineDevices,
    loading,
    error,
    isLegacyMode,
    renameDevice,
    revokeDevice,
    revokeAllDevices,
  } = useDevices();
  const [signingOut, setSigningOut] = useState(false);
  const [signOutError, setSignOutError] = useState<string | null>(null);

  if (isLegacyMode) {
    return (
      <div>
        <div className="mb-6">
          <h1 className="text-2xl font-semibold tracking-tight">Devices</h1>
          <p className="mt-1 text-sm text-muted">
            Manage your signed-in extension devices.
          </p>
        </div>
        <div className="rounded-xl border border-dashed border-border bg-card px-6 py-12 text-center">
          <p className="font-medium">Device management not available yet</p>
          <p className="mt-1 text-sm text-muted">
            This feature requires a database update. Runs will work with any signed-in extension
            until then.
          </p>
        </div>
      </div>
    );
  }

  async function handleSignOutEverywhere() {
    if (!window.confirm("Sign out of all devices? You will be signed out of this browser too.")) {
      return;
    }
    setSigningOut(true);
    setSignOutError(null);
    try {
      await revokeAllDevices();
      router.push("/login");
    } catch (err) {
      setSignOutError(err instanceof Error ? err.message : String(err));
      setSigningOut(false);
    }
  }

  return (
    <div>
      <div className="mb-6 flex items-center justify-between gap-4">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight">Devices</h1>
          <p className="mt-1 text-sm text-muted">
            Manage your signed-in extension devices. Each device has its own session.
          </p>
        </div>
        <button
          type="button"
          disabled={signingOut || devices.length === 0}
          onClick={handleSignOutEverywhere}
          className="rounded-lg border border-danger bg-white px-4 py-2 text-sm font-medium text-danger hover:bg-red-50 disabled:opacity-60"
        >
          {signingOut ? "Signing out…" : "Sign out everywhere"}
        </button>
      </div>

      {signOutError && (
        <p className="mb-4 rounded-md bg-red-50 px-3 py-2 text-sm text-danger">
          {signOutError}
        </p>
      )}

      {error && (
        <p className="mb-4 rounded-md bg-red-50 px-3 py-2 text-sm text-danger">
          {error}
        </p>
      )}

      <div className="mb-6 flex items-center gap-4 rounded-lg border border-border bg-slate-50 px-4 py-3 text-sm">
        <span className="font-medium">
          {onlineDevices.length} device{onlineDevices.length !== 1 ? "s" : ""} online
        </span>
        {onlineDevices.length === 0 && (
          <span className="text-muted">
            · No devices are currently connected. Sign in to the extension to connect a device.
          </span>
        )}
      </div>

      {loading ? (
        <p className="text-sm text-muted">Loading devices…</p>
      ) : devices.length === 0 ? (
        <div className="rounded-xl border border-dashed border-border bg-card px-6 py-12 text-center">
          <p className="font-medium">No devices</p>
          <p className="mt-1 text-sm text-muted">
            Sign in to the Bypass extension to register a device.
          </p>
        </div>
      ) : (
        <div className="grid gap-4">
          {devices.map((device) => (
            <DeviceCard
              key={device.id}
              device={device}
              onRename={renameDevice}
              onRevoke={revokeDevice}
            />
          ))}
        </div>
      )}
    </div>
  );
}
