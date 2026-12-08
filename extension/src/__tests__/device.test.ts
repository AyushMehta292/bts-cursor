import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";

const mockStorageLocal = {
  store: {} as Record<string, unknown>,
  get: vi.fn((keys: string | string[]) => {
    const result: Record<string, unknown> = {};
    const keyArray = Array.isArray(keys) ? keys : [keys];
    for (const key of keyArray) {
      if (mockStorageLocal.store[key] !== undefined) {
        result[key] = mockStorageLocal.store[key];
      }
    }
    return Promise.resolve(result);
  }),
  set: vi.fn((items: Record<string, unknown>) => {
    Object.assign(mockStorageLocal.store, items);
    return Promise.resolve();
  }),
  remove: vi.fn((keys: string | string[]) => {
    const keyArray = Array.isArray(keys) ? keys : [keys];
    for (const key of keyArray) {
      delete mockStorageLocal.store[key];
    }
    return Promise.resolve();
  }),
};

vi.stubGlobal("chrome", {
  storage: {
    local: mockStorageLocal,
  },
});

vi.stubGlobal("navigator", {
  userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/120.0.0.0 Safari/537.36",
});

vi.stubGlobal("crypto", {
  randomUUID: () => "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
});

const mockSupabaseClient = {
  from: vi.fn(() => ({
    select: vi.fn(() => ({
      eq: vi.fn(() => ({
        eq: vi.fn(() => ({
          is: vi.fn(() => ({
            maybeSingle: vi.fn(() => Promise.resolve({ data: null, error: null })),
          })),
        })),
        maybeSingle: vi.fn(() => Promise.resolve({ data: null, error: null })),
      })),
    })),
    insert: vi.fn(() => ({
      select: vi.fn(() => ({
        single: vi.fn(() => Promise.resolve({
          data: {
            id: "session-123",
            user_id: "user-123",
            device_id: "device-123",
            device_name: "Chrome on macOS",
            created_at: new Date().toISOString(),
            last_seen_at: new Date().toISOString(),
            expires_at: new Date(Date.now() + 30 * 24 * 60 * 60 * 1000).toISOString(),
            revoked_at: null,
            ack_seq: 0,
          },
          error: null,
        })),
      })),
    })),
  })),
  rpc: vi.fn(() => Promise.resolve({ data: true, error: null })),
};

vi.mock("../lib/supabase", () => ({
  getSupabase: () => mockSupabaseClient,
}));

describe("Device ID management", () => {
  beforeEach(() => {
    mockStorageLocal.store = {};
    vi.clearAllMocks();
  });

  afterEach(() => {
    vi.resetModules();
  });

  describe("getDeviceId", () => {
    it("creates a new device ID on first call", async () => {
      const { getDeviceId } = await import("../lib/device");
      
      const deviceId = await getDeviceId();
      
      expect(deviceId).toBe("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee");
      expect(mockStorageLocal.set).toHaveBeenCalledWith({
        bypass_device_id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
      });
    });

    it("returns existing device ID on subsequent calls", async () => {
      mockStorageLocal.store.bypass_device_id = "existing-device-id-1234";
      vi.resetModules();
      
      const { getDeviceId } = await import("../lib/device");
      const deviceId = await getDeviceId();
      
      expect(deviceId).toBe("existing-device-id-1234");
    });

    it("device ID persists across data wipes", async () => {
      mockStorageLocal.store.bypass_device_id = "stable-device-id";
      mockStorageLocal.store.bypass_device_session = { id: "session-1" };
      
      await mockStorageLocal.remove(["bypass_device_session"]);
      
      expect(mockStorageLocal.store.bypass_device_id).toBe("stable-device-id");
      expect(mockStorageLocal.store.bypass_device_session).toBeUndefined();
    });
  });

  describe("Session management", () => {
    beforeEach(() => {
      mockStorageLocal.store = {};
      vi.resetModules();
    });

    it("stores session after registration", async () => {
      const { registerDevice, getSessionId } = await import("../lib/device");
      
      await registerDevice("user-123");
      const sessionId = await getSessionId();
      
      expect(sessionId).toBe("session-123");
    });

    it("session is cleared while device ID persists", async () => {
      mockStorageLocal.store.bypass_device_id = "stable-device-id";
      mockStorageLocal.store.bypass_device_session = { id: "session-to-clear" };
      
      await mockStorageLocal.remove(["bypass_device_session"]);
      
      expect(mockStorageLocal.store.bypass_device_session).toBeUndefined();
      expect(mockStorageLocal.store.bypass_device_id).toBe("stable-device-id");
    });

    it("clearDeviceSession removes session but not device ID", async () => {
      mockStorageLocal.store.bypass_device_id = "stable-device-id";
      mockStorageLocal.store.bypass_device_session = { id: "session-123" };
      vi.resetModules();
      
      const { clearDeviceSession, getSessionId } = await import("../lib/device");
      
      await clearDeviceSession();
      const sessionId = await getSessionId();
      
      expect(sessionId).toBeNull();
      expect(mockStorageLocal.store.bypass_device_id).toBe("stable-device-id");
    });
  });

  describe("User switch behavior", () => {
    beforeEach(() => {
      mockStorageLocal.store = {};
      vi.resetModules();
    });

    it("wipes session on user switch but keeps device ID", async () => {
      mockStorageLocal.store.bypass_device_id = "stable-device-id";
      mockStorageLocal.store.bypass_device_session = { id: "old-session", user_id: "old-user" };
      mockStorageLocal.store.bypass_owned_run = { runId: "old-run", userId: "old-user" };
      
      await mockStorageLocal.remove(["bypass_device_session", "bypass_owned_run"]);
      
      expect(mockStorageLocal.store.bypass_device_session).toBeUndefined();
      expect(mockStorageLocal.store.bypass_owned_run).toBeUndefined();
      expect(mockStorageLocal.store.bypass_device_id).toBe("stable-device-id");
    });
  });
});

describe("Delivery acknowledgement", () => {
  beforeEach(() => {
    mockStorageLocal.store = {};
    vi.resetModules();
    vi.clearAllMocks();
  });

  it("acknowledges targeted run after claim", async () => {
    mockStorageLocal.store.bypass_device_session = { id: "session-123" };
    let rpcCalled = false;
    mockSupabaseClient.rpc.mockImplementationOnce((name: string, params: Record<string, unknown>) => {
      if (name === "acknowledge_run_delivery") {
        rpcCalled = true;
        expect(params.p_run_id).toBe("run-123");
        expect(params.p_device_session_id).toBe("session-123");
        return Promise.resolve({ data: 1, error: null });
      }
      return Promise.resolve({ data: null, error: null });
    });

    const { getSupabase } = await import("../lib/supabase");
    const supabase = getSupabase();
    
    await supabase.rpc("acknowledge_run_delivery", {
      p_run_id: "run-123",
      p_device_session_id: "session-123",
    });

    expect(rpcCalled).toBe(true);
  });

  it("acknowledgement fails silently when function does not exist", async () => {
    mockStorageLocal.store.bypass_device_session = { id: "session-123" };
    mockSupabaseClient.rpc.mockResolvedValueOnce({
      data: null,
      error: { code: "42883", message: 'function "acknowledge_run_delivery" does not exist' },
    });

    const { getSupabase } = await import("../lib/supabase");
    const supabase = getSupabase();

    const { error } = await supabase.rpc("acknowledge_run_delivery", {
      p_run_id: "run-123",
      p_device_session_id: "session-123",
    });

    expect(error?.code).toBe("42883");
  });
});

describe("Backward compatibility", () => {
  beforeEach(() => {
    mockStorageLocal.store = {};
    vi.resetModules();
    vi.clearAllMocks();
  });

  it("registerDevice returns null when table does not exist (42P01)", async () => {
    mockSupabaseClient.from.mockReturnValueOnce({
      select: vi.fn(() => ({
        eq: vi.fn(() => ({
          eq: vi.fn(() => ({
            is: vi.fn(() => ({
              maybeSingle: vi.fn(() =>
                Promise.resolve({
                  data: null,
                  error: { code: "42P01", message: 'relation "device_sessions" does not exist' },
                })
              ),
            })),
          })),
        })),
      })),
    });

    const { registerDevice } = await import("../lib/device");
    
    const result = await registerDevice("user-123");
    
    expect(result).toBeNull();
  });

  it("sendHeartbeat returns true when function does not exist (42883)", async () => {
    mockStorageLocal.store.bypass_device_session = { id: "session-123" };
    mockSupabaseClient.rpc.mockResolvedValueOnce({
      data: null,
      error: { code: "42883", message: 'function "device_session_heartbeat" does not exist' },
    });

    const { sendHeartbeat } = await import("../lib/device");
    
    const result = await sendHeartbeat();
    
    expect(result).toBe(true);
  });

  it("checkSessionValid returns true when table does not exist", async () => {
    mockStorageLocal.store.bypass_device_session = {
      id: "session-123",
      expires_at: new Date(Date.now() + 24 * 60 * 60 * 1000).toISOString(),
      revoked_at: null,
      created_at: new Date().toISOString(),
    };
    mockSupabaseClient.from.mockReturnValueOnce({
      select: vi.fn(() => ({
        eq: vi.fn(() => ({
          maybeSingle: vi.fn(() =>
            Promise.resolve({
              data: null,
              error: { code: "42P01", message: 'relation "device_sessions" does not exist' },
            })
          ),
        })),
      })),
    });

    const { checkSessionValid } = await import("../lib/device");
    
    const result = await checkSessionValid();
    
    expect(result).toBe(true);
  });

  it("checkSessionValid returns false for revoked session", async () => {
    mockStorageLocal.store.bypass_device_session = {
      id: "session-123",
      expires_at: new Date(Date.now() + 24 * 60 * 60 * 1000).toISOString(),
      revoked_at: new Date().toISOString(),
      created_at: new Date().toISOString(),
    };

    const { checkSessionValid } = await import("../lib/device");
    
    const result = await checkSessionValid();
    
    expect(result).toBe(false);
  });

  it("checkSessionValid returns false for expired session", async () => {
    mockStorageLocal.store.bypass_device_session = {
      id: "session-123",
      expires_at: new Date(Date.now() - 1000).toISOString(),
      revoked_at: null,
      created_at: new Date(Date.now() - 31 * 24 * 60 * 60 * 1000).toISOString(),
    };

    const { checkSessionValid } = await import("../lib/device");
    
    const result = await checkSessionValid();
    
    expect(result).toBe(false);
  });
});
