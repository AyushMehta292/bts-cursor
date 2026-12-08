"use client";

import { useDevices } from "@/lib/hooks/useDevices";

export function NoDeviceBanner() {
  const { hasOnlineDevice, loading, isLegacyMode } = useDevices();

  if (loading || hasOnlineDevice || isLegacyMode) {
    return null;
  }

  return (
    <div className="mb-6 rounded-lg border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-800">
      <div className="flex items-center gap-2">
        <svg
          className="h-5 w-5 flex-shrink-0"
          fill="none"
          viewBox="0 0 24 24"
          stroke="currentColor"
        >
          <path
            strokeLinecap="round"
            strokeLinejoin="round"
            strokeWidth={2}
            d="M12 9v2m0 4h.01m-6.938 4h13.856c1.54 0 2.502-1.667 1.732-3L13.732 4c-.77-1.333-2.694-1.333-3.464 0L3.34 16c-.77 1.333.192 3 1.732 3z"
          />
        </svg>
        <span>
          <strong>No device online.</strong> Sign in to the Bypass extension to start runs.
          If the extension is signed in to a different account, sign out and sign in with this account.
        </span>
      </div>
    </div>
  );
}
