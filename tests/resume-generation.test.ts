import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { SupabaseClient } from "@supabase/supabase-js";
import type { Database } from "../src/integrations/supabase/types";

const fake = vi.hoisted(() => ({
  provider: vi.fn(),
  adminRpc: vi.fn(),
  rpc: vi.fn(),
  from: vi.fn(),
}));
vi.mock("../src/lib/openai-fetch", () => ({ openAIFetch: fake.provider }));
vi.mock("@/integrations/supabase/client.server", () => ({ supabaseAdmin: { rpc: fake.adminRpc } }));
import { tailorResumeInternal } from "../src/lib/resume-generation.server";

const user = "00000000-0000-4000-8000-000000000315";
const job = "00000000-0000-4000-8000-000000000001";
const reservation = "00000000-0000-4000-8000-000000000002";
const resume = "00000000-0000-4000-8000-000000000003";
const cover = "00000000-0000-4000-8000-000000000004";
const client = { rpc: fake.rpc, from: fake.from } as unknown as SupabaseClient<Database>;
const args = {
  title: "Operations Manager",
  company: "Test Co",
  job_description: "Manage support operations and customer service.",
  job_id: job,
  save: true,
};
const output = {
  matchScore: 80,
  summary: "Experienced support operations manager.",
  skills: ["Operations"],
  bullets: ["Improved support SLA."],
  keywords: ["support"],
  cover: "I bring practical support operations experience.",
  explanation: "Relevant experience.",
  ats_readability: 90,
};

beforeEach(() => {
  vi.clearAllMocks();
  vi.stubEnv("OPENAI_API_KEY", "fake-test-key");
  vi.stubEnv("RETRY_REPAIR_ENABLED", "false");
  fake.rpc.mockResolvedValue({ data: reservation, error: null });
  fake.adminRpc.mockImplementation(async (name: string) => ({
    data: name === "retry_record_usage" ? 2 : true,
    error: null,
  }));
  fake.provider.mockResolvedValue(
    new Response(
      JSON.stringify({
        choices: [{ message: { content: JSON.stringify(output) } }],
        usage: { prompt_tokens: 100, completion_tokens: 50 },
      }),
    ),
  );
  fake.from.mockImplementation((table: string) => {
    const chain = {
      select: vi.fn(() => chain),
      eq: vi.fn(() => chain),
      insert: vi.fn(() => chain),
      gte: vi.fn(async () => ({ data: [], error: null })),
      maybeSingle: vi.fn(async () => ({
        data: {
          id: table === "resume_versions" ? resume : table === "cover_letters" ? cover : job,
        },
        error: null,
      })),
      in: vi.fn(async () => ({ data: [{ id: job }], error: null })),
    };
    return chain;
  });
});
afterEach(() => vi.unstubAllEnvs());

describe("resume authorization and cutover compatibility", () => {
  it("reserves atomically and records saved output through the trusted RPC even with retries disabled", async () => {
    expect(await tailorResumeInternal(client, user, args)).toMatchObject({
      resume_id: resume,
      cover_id: cover,
    });
    expect(fake.rpc).toHaveBeenCalledWith("retry_reserve_usage", { p_user: user, p_job: job });
    expect(fake.adminRpc).toHaveBeenCalledWith(
      "retry_finish_usage",
      expect.objectContaining({
        p_user: user,
        p_reservation: reservation,
        p_result: expect.objectContaining({ success: true, resume_id: resume, cover_id: cover }),
      }),
    );
    expect(fake.provider).toHaveBeenCalledTimes(1);
    expect(fake.from).not.toHaveBeenCalledWith("openai_usage");
  });
  it("preserves pre-migration generation only when the reservation RPC is absent and retries are disabled", async () => {
    fake.rpc.mockResolvedValue({ data: null, error: { code: "PGRST202" } });
    expect(await tailorResumeInternal(client, user, args)).toMatchObject({
      resume_id: resume,
      cover_id: cover,
    });
    expect(fake.adminRpc).toHaveBeenCalledWith(
      "retry_record_usage",
      expect.objectContaining({ p_user: user }),
    );
    expect(fake.from).toHaveBeenCalledWith("openai_usage");
  });
  it("fails closed at the daily limit without calling the provider", async () => {
    fake.rpc.mockResolvedValue({
      data: null,
      error: { message: "DAILY_LIMIT: 25", code: "P0001" },
    });
    await expect(tailorResumeInternal(client, user, args)).rejects.toThrow("DAILY_LIMIT: 25");
    expect(fake.provider).not.toHaveBeenCalled();
  });
  it("fails closed on permission errors without falling back to legacy generation", async () => {
    fake.rpc.mockResolvedValue({
      data: null,
      error: { message: "permission denied", code: "42501" },
    });
    await expect(tailorResumeInternal(client, user, args)).rejects.toThrow("permission denied");
    expect(fake.provider).not.toHaveBeenCalled();
  });
  it("requires the reservation schema when repaired execution is enabled", async () => {
    vi.stubEnv("RETRY_REPAIR_ENABLED", "true");
    fake.rpc.mockResolvedValue({ data: null, error: { code: "PGRST202" } });
    await expect(tailorResumeInternal(client, user, args)).rejects.toThrow(
      "Usage enforcement unavailable",
    );
    expect(fake.provider).not.toHaveBeenCalled();
  });
  it("rejects a foreign or missing job before reservations or provider calls", async () => {
    fake.from.mockImplementation(() => ({
      select: () => ({
        eq: () => ({ eq: () => ({ maybeSingle: async () => ({ data: null, error: null }) }) }),
      }),
    }));
    await expect(tailorResumeInternal(client, user, args)).rejects.toThrow("Job not found");
    expect(fake.rpc).not.toHaveBeenCalled();
    expect(fake.provider).not.toHaveBeenCalled();
  });
  it("records a failed provider attempt without marking usage successful", async () => {
    fake.provider.mockRejectedValue(new Error("Simulated quota exhaustion"));
    await expect(tailorResumeInternal(client, user, args)).rejects.toThrow(
      "Simulated quota exhaustion",
    );
    expect(fake.adminRpc).toHaveBeenCalledWith(
      "retry_finish_usage",
      expect.objectContaining({ p_result: expect.objectContaining({ success: false }) }),
    );
  });
  it("surfaces a success logging failure without recertifying consumed capacity as failure", async () => {
    fake.adminRpc.mockResolvedValue({ data: null, error: { message: "Simulated log outage" } });
    await expect(tailorResumeInternal(client, user, args)).rejects.toThrow(
      "Generation usage could not be recorded",
    );
    expect(fake.provider).toHaveBeenCalledTimes(1);
    expect(fake.adminRpc).toHaveBeenCalledTimes(1);
    expect(fake.adminRpc).toHaveBeenCalledWith(
      "retry_finish_usage",
      expect.objectContaining({ p_result: expect.objectContaining({ success: true }) }),
    );
  });
  it("does not recertify a success when the logging acknowledgement is lost", async () => {
    fake.adminRpc.mockRejectedValue(new Error("Simulated lost acknowledgement"));
    await expect(tailorResumeInternal(client, user, args)).rejects.toThrow(
      "Simulated lost acknowledgement",
    );
    expect(fake.adminRpc).toHaveBeenCalledTimes(1);
    expect(fake.provider).toHaveBeenCalledTimes(1);
  });
});
