# Step 315F — Controlled Production Cutover Checklist (NOT EXECUTED)

**GO for staged review only; NO-GO for production.** Every production action below requires separate written approval. SQL and smoke calls are future instructions, not actions taken in Step 315F.

## 0. Release prerequisites — before any production action
- [x] S1/S2 and Step 315F concurrency repairs staged: table/column grants revoked, owner reads preserved, tombstones protect identity/attempts/history, owner-wide quota locks, cross-date holds, immutable finalization and failure atomicity; **77 targeted tests pass, 0 final failures** (51 isolated SQL + 26 fake-provider/policy/orchestration tests).
- [x] Adversarial 24/25 and 25/25 tests, same-lock blocking proof, 64-request remove/recreate and duplicate finish races, expired lease/old reservation tests, authorization tests and all 25 original fixture-row equality checks pass. Production records were not read or processed.
- [ ] Approve conservative unknown-outcome accounting: all reserved/failed holds persist across UTC dates without TTL or refunds. Crashed workers can permanently reduce available capacity; recovery requires provider-outcome evidence and separately reviewed reconciliation, never deletion/reset. No automatic recovery/refund mechanism is authorized or implemented.
- [ ] Confirm the production request transaction isolation is READ COMMITTED. All three usage RPCs fail closed under REPEATABLE READ/SERIALIZABLE to prevent stale-snapshot counting.
- [ ] Reconcile missing Steps 314AV–314AW audits and review known dependency/lint debt. Focused lint passed; current broad lint timed out, not a clean result.
- [ ] Obtain an **independent production-mode build in an authorized isolated CI/release environment**, actual exit code 0, source revision, artifact hash and build log. Workspace manual app builds are forbidden; preview build OK is not independent production evidence. Do not use publishing as the first build verification.
- [ ] Inspect the artifact for server-only credential boundaries, the non-mutating 410 hook and both off-by-default flags; active cron triggers must be absent. Scheduled-event verification is a later activation gate.
- [ ] On an isolated database with realistic schema, verify full authenticated generation/readback and hardened RPC compatibility, including flags-off atomic reservations. Local tests use fakes and a simplified schema, not a published end-to-end run. The absent-RPC fallback remains non-atomic and must not be used for production generation during cutover; permission failures never fall back.
- [ ] Verify required existing tables/columns: queue/usage, jobs, resumes, covers, applications, interview prep; unique queue `(user_id,job_id,kind)`; `auth.uid()`, `auth.role()`, `gen_random_uuid()`, standard PG functions and required service-role table grants. No new profiles/auth-table changes.
- [ ] Confirm reviewed candidate SHA-256: `445bfe1aaf9fd67b47f992869d9d53a409919fdfd074803e603ced772e7f0a0d` (**393 lines**). Review-only SQL is not additive-only: it also removes unsafe grants/policies. Step 315F diff/evidence: `step-315f-migration.diff`, `step-315f-verification.txt`.
- [ ] Agree maintenance window, suppress interactive generation by an approved operational procedure, and obtain approval for each numbered step. Do not edit flags or schedules while planning.

## 1. Private backup — prerequisite: §0 and approved read-only export
- [ ] Collect a transactionally consistent snapshot (repeatable-read, read-only) of **all columns of all 25 queue rows**, their complete history, timestamps/attempt counts, and usage evidence. Keep exports in authorized private storage, never repository docs/public assets. No secret-bearing cron command export.
- [ ] Within the same snapshot save row-by-row JSON, counts and fingerprints:
  `SELECT count(*), sum(retry_attempts), md5(string_agg(to_jsonb(q)::text, ',' ORDER BY id)), md5(string_agg(history::text, ',' ORDER BY id)), max(updated_at) FROM public.ai_retry_queue q;`
- [ ] Expect the historical baseline count 25 / attempts sum 0; any difference requires investigation, not a reset. Record snapshot UTC time and export checksum. Do not assume the legacy heartbeat was idle during export.
- [ ] Include usage logs and, if present, reservations/controls/packet leases and generated-artifact references in private backups.

## 2. Pause job 1 and drain — prerequisite: §1, explicit schedule approval, privileged path
- [ ] Re-identify job: `SELECT jobid, jobname, schedule, active FROM cron.job WHERE jobname='ai-retry-queue-heartbeat';` Historical result: jobid 1, */15, active true; stop if changed.
- [ ] With an authorized privileged execution path that can manage cron: `SELECT cron.alter_job(1, active := false);` No permission workaround; if the tool cannot execute this operation, stop. Ordinary app roles and the sandbox read role do not have this access.
- [ ] Verify `SELECT active FROM cron.job WHERE jobid=1;` returns false. **Never reactivate as rollback.**
- [ ] Account for runs started before pause and pending HTTP callbacks; pausing a schedule does not cancel an in-flight invocation. Inspect only execution metadata, not credentials: `SELECT runid,start_time,end_time,status FROM cron.job_run_details WHERE jobid=1 ORDER BY start_time DESC LIMIT 20;`
- [ ] After all prior invocations finish, record a fresh private stable snapshot and baseline UTC time. Prove 60 minutes with no queue writes before publishing; unexplained drift is a stop condition, never repaired by overwriting records.

## 3. Publish hardened app — prerequisite: approved artifact, §2 clean for 60 minutes, separate publish approval
- [ ] Release only reviewed source containing the 410 endpoint and trusted usage/queue compatibility; capture actual publish-time build outcome and artifact identity. Do not activate flags or add a cron trigger.
- [ ] Confirm both `RETRY_REPAIR_ENABLED` and `AUTONOMOUS_RETRY_ENABLED` remain unset/false; active wrangler has no `triggers.crons`.
- [ ] Approved smoke: one unauthenticated POST to `/api/public/hooks/retry-queue` returns 410; full queue snapshot unchanged. Do not invoke the old production endpoint before retirement.
- [ ] Public page/auth smoke and owner-read monitoring work. Until migration, missing-RPC compatibility remains; do not run provider generation in the production maintenance window.

## 4. Apply exact staged migration — prerequisite: §3, dependency review, backup, separate migration approval
- [ ] Apply canonical `docs/retry-repair/review-migration.sql` byte-for-byte using the migration tool, not ad-hoc SQL. Refresh generated types only after approved schema application.
- [ ] Verify owner SELECT and no authenticated/anonymous write privileges at both layers:
  `SELECT has_table_privilege('authenticated','public.openai_usage','SELECT'), has_table_privilege('authenticated','public.openai_usage','INSERT,UPDATE,DELETE'), has_any_column_privilege('authenticated','public.openai_usage','INSERT,UPDATE');` Expected true/false/false; repeat for ai_retry_queue and anonymous roles.
- [ ] Verify 12 fixed-search-path SECURITY DEFINER RPCs; anon EXECUTE false for all; authenticated EXECUTE only reserve/enqueue/remove/resume; service-role EXECUTE true. No policy grants owner writes. Verify via catalog reads, never by attempting production mutations.
- [ ] Read definitions of reserve/append/finalize: same `hashtextextended(p_user::text || ':usage',0)` transaction lock, READ COMMITTED guard, real-time UTC evidence, all non-success holds counted regardless of date, explicit boolean result and identical-only duplicate finish. Reservation status permits only reserved/succeeded/failed. No expiry/refund path or decrementing counter.
- [ ] Compare every original queue field to stable snapshot, excluding only new columns (`lease_token`,`lease_expires_at`,`started_at`,`duration_ms`,`estimated_cost_cents`); new defaults NULL/0. Counts, attempts, history and timestamps must match exactly.
- [ ] Keep new controls unseeded/default disabled, UI execution frozen, both flags off. Atomic limits now protect legitimate generation when the schema exists without authorizing queued retries.

## 5. Prove no heartbeat writes — prerequisite: §2 drain; before release at +0/+15/+30/+60, then through 24 hours
- [ ] `SELECT runid,start_time,end_time,status FROM cron.job_run_details WHERE jobid=1 AND start_time > '<pause_UTC>' ORDER BY start_time;` Expected zero new runs. Check pre-pause in-flight runs separately.
- [ ] At each interval compare full original-field snapshot/history/updated_at against **post-drain** baseline, not the pre-pause snapshot if a known in-flight run completed later.
- [ ] `SELECT count(*) FROM public.ai_retry_queue WHERE updated_at > '<stable_baseline_UTC>';` Expected 0 while all queue writers are frozen.
- [ ] Retired endpoint still returns 410, flags off, no native trigger. Any divergence: stop and preserve evidence; no reset/truncation/restoration without separate approval.

## 6. Permanently unschedule job 1 — prerequisite: 24 hours clean, separate approval
- [ ] Privileged action `SELECT cron.unschedule(1);` then `SELECT jobid FROM cron.job WHERE jobid=1;` returns no rows. Preserve only credential-free schedule/execution metadata privately.
- [ ] Never re-create the heartbeat in rollback.

## 7. Replacement scheduler — separate release and approval, NOT authorized here
- [ ] Remains disabled after remediation: flags off, no active cron trigger, controls default off, existing records unprocessed.
- [ ] Before proposing activation obtain isolated native scheduled-event dry run and binding consistency proof, ownership/quota/lease checks, approved cap/safety settings and explicit activation approval. Do not process the 25 records as a test.

## Rollback — never restore the unsafe write paths
- Keep job 1 paused/absent and both flags off. Retain hardened grants, owner-read policies and audit/RPC objects.
- App rollback requires a reviewed 410-compatible artifact supporting hardened RPCs. Older direct-write artifacts are incompatible; fail closed instead of re-granting writes.
- Optional schema withdrawal requires private backups, quiescence and explicit destructive approval; all 12 RPCs are covered in `rollback-plan.md`, and client write privileges are never restored. It is not an operational compatibility rollback.
- If integrity diverges, stop and compare private snapshots; restoring any data requires its own approval, never an attempt/history reset.
- Retain owner-wide locking and cross-date holds in rollback-compatible artifacts; never reintroduce owner/day snapshot gaps or convert an ambiguous successful finalization into failure. Optional down-SQL was checked only inside a local transaction ending in ROLLBACK (exit 0).
