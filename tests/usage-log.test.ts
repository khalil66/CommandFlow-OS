import { beforeEach, describe, expect, it, vi } from "vitest";
import type { SupabaseClient } from "@supabase/supabase-js";
import type { Database } from "../src/integrations/supabase/types";

const fake = vi.hoisted(() => ({ rpc: vi.fn(), insert: vi.fn(), from: vi.fn() }));
vi.mock("@/integrations/supabase/client.server", () => ({
  supabaseAdmin: { rpc: fake.rpc },
}));

import { recordOpenAIUsage } from "../src/lib/usage-log.server";
import type { UsageLogEntry } from "../src/lib/usage-log.server";

const userId = "00000000-0000-4000-8000-000000000315";
const client = { from: fake.from } as unknown as SupabaseClient<Database>;

beforeEach(() => {
  vi.clearAllMocks();
  fake.insert.mockResolvedValue({ error: null });
  fake.from.mockReturnValue({ insert: fake.insert });
  fake.rpc.mockResolvedValue({ data: 1, error: null });
});

describe("trusted usage logging", () => {
  it("uses the service-role RPC without a direct table write", async () => {
    await recordOpenAIUsage(client, userId, { kind: "resume", success: true });
    expect(fake.rpc).toHaveBeenCalledWith("retry_record_usage", {
      p_user: userId,
      p_rows: [{ kind: "resume", success: true, user_id: userId }],
    });
    expect(fake.insert).not.toHaveBeenCalled();
  });

  it("falls back only when the pre-migration RPC is absent", async () => {
    fake.rpc.mockResolvedValue({ data: null, error: { code: "PGRST202" } });
    await recordOpenAIUsage(client, userId, { kind: "resume", success: false });
    expect(fake.insert).toHaveBeenCalledWith([{ kind: "resume", success: false, user_id: userId }]);
  });

  it("fails closed on permission errors instead of bypassing protections", async () => {
    fake.rpc.mockResolvedValue({ data: null, error: { code: "42501" } });
    await expect(
      recordOpenAIUsage(client, userId, { kind: "resume", success: true }),
    ).rejects.toThrow("Usage logging unavailable");
    expect(fake.insert).not.toHaveBeenCalled();
  });

  it("rejects forged extra fields before any database call", async () => {
    await expect(
      recordOpenAIUsage(client, userId, {
        kind: "resume",
        success: true,
        id: "00000000-0000-4000-8000-000000000001",
      } as unknown as UsageLogEntry),
    ).rejects.toThrow();
    expect(fake.rpc).not.toHaveBeenCalled();
    expect(fake.insert).not.toHaveBeenCalled();
  });
});
