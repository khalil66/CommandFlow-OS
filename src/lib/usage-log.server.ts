import type { SupabaseClient } from "@supabase/supabase-js";
import type { Database, Json } from "@/integrations/supabase/types";
import { z } from "zod";
import { retryDb } from "./retry-database.server";

const usageEntrySchema = z
  .object({
    kind: z.string().min(1).max(100),
    success: z.boolean(),
    job_id: z.string().uuid().nullish(),
    model: z.string().max(100).nullish(),
    error: z.string().max(500).nullish(),
    prompt_tokens: z.number().int().nonnegative().nullish(),
    completion_tokens: z.number().int().nonnegative().nullish(),
    estimated_cost_cents: z.number().nonnegative().nullish(),
    resume_version_id: z.string().uuid().nullish(),
    cover_letter_id: z.string().uuid().nullish(),
    match_score: z
      .number()
      .min(0)
      .max(100)
      .transform((value) => Math.round(value))
      .nullish(),
  })
  .strict();

export type UsageLogEntry = z.input<typeof usageEntrySchema>;

/**
 * Server-only usage append. The RPC is service-role-only; the direct insert
 * fallback exists solely for the publish-before-migration cutover window.
 */
export async function recordOpenAIUsage(
  client: SupabaseClient<Database>,
  userId: string,
  entries: UsageLogEntry | UsageLogEntry[],
) {
  z.string().uuid().parse(userId);
  const parsed = z.array(usageEntrySchema).min(1).max(2).parse([entries].flat());
  const jobIds = [...new Set(parsed.map((entry) => entry.job_id).filter(Boolean))] as string[];
  if (jobIds.length) {
    const { data: jobs, error } = await client
      .from("job_listings")
      .select("id")
      .eq("user_id", userId)
      .in("id", jobIds);
    if (error || jobs?.length !== jobIds.length) throw new Error("Usage job not found");
  }

  const rows = parsed.map((entry) => ({ ...entry, user_id: userId }));
  const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
  const { data, error } = await retryDb(supabaseAdmin).rpc("retry_record_usage", {
    p_user: userId,
    p_rows: rows as unknown as Json,
  });
  if (!error) {
    if (data !== rows.length) throw new Error("Usage logging was not confirmed");
    return;
  }
  if (error.code !== "PGRST202") throw new Error("Usage logging unavailable");

  // Compatibility only while the published app predates the staged migration.
  const { error: fallbackError } = await client.from("openai_usage").insert(rows);
  if (fallbackError) throw new Error("Usage logging unavailable");
}
