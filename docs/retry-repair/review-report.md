# Step 315F — Final queue integrity and AI usage concurrency verification

Verified **2026-12-02T04:54:16Z**. **77 targeted tests PASS; 0 final failures. GO for staged review only; NO-GO for production or automation activation.** This section supersedes earlier readiness/concurrency claims. Production was neither queried nor modified in Step 315F.

## Baseline findings and exact staged repairs

The new adversarial suite first ran against the unchanged Step 315E SQL on a fresh disposable cluster: **17 tests, 12 passed, 5 failed, exit 1**. All four queue tests passed; existing tombstone/uniqueness behavior needed no queue SQL changes. The failures were:

1. Conflicting finalization returned success instead of rejecting the changed payload; it did not overwrite the original evidence, but acknowledged an incompatible result.
2. Old pending reservations stopped counting after UTC rollover: 25 extra requests were admitted.
3. Old failed/unknown reservations also stopped counting: 25 extra requests were admitted.
4. Expired queue/packet leases plus old reservations admitted 25 extra requests; lease expiry is not proof the provider stopped.
5. A previous-day pending request racing late finalization at 24/25 admitted one extra reservation.

Canonical SQL now has **393 lines**, SHA-256 **`445bfe1aaf9fd67b47f992869d9d53a409919fdfd074803e603ced772e7f0a0d`**. Exact patch from Step 315E is `step-315f-migration.diff`:

- `retry_reserve_usage`, `retry_record_usage` and `retry_finish_usage` use the **same owner-wide advisory transaction lock**, `hashtextextended(p_user::text || ':usage',0)`, instead of owner/date locks. The real UTC day is calculated after lock acquisition; usage evidence and completion timestamps use `clock_timestamp()`, avoiding transaction-start backdating.
- All three usage operations require **READ COMMITTED** and reject stale-snapshot isolation modes. This is a fail-closed compatibility requirement, not an attempt to change production transaction settings.
- Every `reserved` or `failed` reservation counts toward both daily limits **across all dates**. Successful usage evidence counts on its logging UTC day; successful reservations are not also counted. No timer expires a reservation, no lease recovery releases usage, and no refund/decrement/delete operation exists. The formula is `today's successful kind rows + all non-success holds < 25` before reserving.
- Reservation status CHECK allows only `reserved`, `succeeded`, `failed`; result certification requires an explicit boolean success. Identical duplicate finalization returns true without new logs; a conflicting payload raises an error without changing evidence. Negative token/cost inputs roll back the whole transaction.
- Result append and reservation transition remain in one transaction: second-row logging failure rolls back both rows and leaves the reservation held. A missing acknowledgement may leave either a committed success or a pending hold, never released capacity.
- `tailorResumeInternal` no longer attempts a second, false certification after a successful-result logging call fails or loses its acknowledgement. It surfaces the error; existing provider failure handling conservatively consumes its hold.
- No new RPC, schedule, cron configuration, production migration, queue column, queue reset or feature was added. Existing 12 RPC signatures and queue uniqueness remain unchanged; authorization hardening from Step 315E is retained.

## Queue integrity results

- Owner removal is a tombstone: original ID, `(user_id,job_id,kind)` uniqueness, retry attempts, original max attempts and prior history survive; one removal event is appended only once. **64 competing removal/re-enqueue requests** retain exactly one original row and do not revive it.
- Exhausted re-enqueue with a higher requested maximum returns the original ID but leaves the **entire row unchanged**. It cannot claim another attempt.
- A real local fifth claim followed by failure, removal and recreation cannot claim a sixth attempt; attempts remain 5 and all three audit events remain.
- Removal racing claiming produces only removed/unleased/0 attempts or retrying/leased/1 attempt; it cannot revoke an active lease. No history reset.
- The existing **24-worker/36-row** claim test still claims all 36 exactly once. SKIP LOCKED, paused controls, attempt caps, expired tokens, missing artifacts and service-role guards all pass.

## Exact final test results

| Suite | Tests | Failures | Exit |
|---|---:|---:|---:|
| `tests/retry-database.test.py` | 13 | 0 | 0 |
| `tests/retry-security.test.py` | 10 | 0 | 0 |
| `tests/retry-independent.test.py` | 7 | 0 | 0 |
| `tests/retry-concurrency.test.py` | 21 | 0 | 0 |
| `tests/retry-policy.test.ts` | 6 | 0 | 0 |
| `tests/retry-processor.test.ts` | 7 | 0 | 0 |
| `tests/usage-log.test.ts` | 4 | 0 | 0 |
| `tests/resume-generation.test.ts` | 9 | 0 | 0 |
| **Total** | **77** | **0** | **all 0** |

Final SQL suites ran sequentially against the **exact final candidate on a newly initialized PostgreSQL 17.12 cluster**, Unix socket `/tmp/retry-pg`, port 55439, **no TCP listener**; synthetic identities/artifacts only. SQL applied with `psql -1 -v ON_ERROR_STOP=1`, locally only. Database tests total 51. Vitest uses the isolated standalone config with max 2 workers and fake providers; 26 tests pass. No real provider/ATS calls. Final output and exact commands: `step-315f-verification.txt`.

- At **24/25** prior resume successes, 64 concurrent authenticated requests admit **exactly 1**. At **25/25** covers, 64 admit **0**; existing tests independently prove the full resume cap.
- At **24 pending**, 24 concurrent finalizations plus 64 new requests admit exactly 1; total reservations 25. Existing 25 pending finalizations plus 100 requests admit 0 extra; 25 reservations/50 successful usage rows remain.
- 64 identical success finalizations create exactly two rows and total cost 2 cents, leaving exactly 24 slots; 64 identical failure finalizations do not refund a slot. No mutable counters or negative balances exist.
- Old pending/failed holds, expired leases and late previous-day results retain capacity. With 24 successes plus one previous-day pending request, concurrent late finish/new requests admit 0 extra and end at 25 successful resume rows.
- A deliberately held owner-wide advisory lock blocks **reserve, append and previous-day finish simultaneously**; all wait on the same database lock before continuing.
- Logging failure after the first attempted row inserts no evidence, retains pending status and admits 0 new requests at capacity; after the local failure trigger is removed, finalization succeeds without opening capacity.
- Anonymous/missing identity, cross-owner reads/RPCs, direct writes to usage/queue/reservations, forged finalization, lease tampering and attempts/history/deletion attacks are denied. Owner reads work. Service-role-only operations retain fixed search paths and grants.
- Unsupported refunded/expired/cancelled reservation statuses, malformed results and stale-snapshot transaction modes are rejected. They cannot release held capacity.

## Full 25-row fixture preservation and production boundary

After every SQL suite and the optional down-SQL check, **all 25 synthetic pre-migration rows have identical original fields**, including every history entry, timestamp, ID and attempts. Count **25**, attempts sum **0**, full JSON equality **true**; before/after legacy-field MD5 both **`f705a0a1b51c48dea4989117c5a94555`**. Five additive queue columns retain NULL/0 defaults. This is fixture evidence, **not a snapshot or certification of the actual 25 production records**.

No production database tool/query, export, schedule pause/change, migration application, deployment, retry processing, provider request, attempt/history reset or automation activation occurred. The independent legacy job 1 was last observed active; its current state and production drift were not rechecked here. Existing automation may still write independently. Replacement flags/configuration were not changed.

## File-by-file Step 315F scope

| File | Change |
|---|---|
| `docs/retry-repair/review-migration.sql` | Owner-wide locking, READ COMMITTED guards, real UTC evidence, cross-date holds, status/result validation, immutable duplicate finish. No queue behavior changes. |
| `src/lib/resume-generation.server.ts` | Do not recertify ambiguous successful logging as failure. |
| `tests/retry-concurrency.test.py` | 21 new adversarial SQL/concurrency/authorization tests kept in the project. |
| `tests/resume-generation.test.ts` | Two added logging-outage/lost-acknowledgement tests; 9 generation tests total. |
| `AGENTS.md` | Replaces owner/day lock rule; records persistent holds, immutable finalization and isolation precondition. |
| `roadmap.md` | Step 315F completed; existing external release blockers remain open. |
| `review-report.md`, `cutover-checklist.md`, `rollback-plan.md` | Exact findings/counts, SQL, safe recovery constraints and unchanged production approval gates. |
| `step-315f-migration.diff`, `step-315f-verification.txt` | Complete migration patch and durable raw result evidence. |

No intentional dependency, lockfile, managed auth/types, active wrangler, route/UI or production setting edits. Focused ESLint on both changed TS files: **exit 0, zero findings**. Python syntax compilation passed. Full-project lint was not rerun; Step 315E broad lint timed out and historical lint/dependency debt is not newly certified. Automatic preview latest observed **2026-12-02T04:52:25Z build OK**; independent production build **NOT RUN, exit N/A**, prohibited in this workspace. No Worker bundle/native-event evidence is available.

## Remaining risks and GO/NO-GO

| Severity / prerequisite | Status |
|---|---|
| High: production usage/queue client writes | Locally closed in candidate only; remain unresolved in production until approved cutover. |
| High: legacy mutating heartbeat | Last observed active; requires separately approved backup, pause/drain, retired 410 release and observation. Never reactivate in rollback. |
| Availability: unknown-outcome holds | Safety is fail-closed, but failed/unknown holds can persist indefinitely and exhaust capacity. No expiry/refund/reconciliation feature exists. Provider-outcome evidence and separate review/approval are required before freeing capacity. |
| High compatibility: missing-RPC fallback | Existing flags-off/absent-schema path remains non-atomic before migration. Generation must be suppressed during approved maintenance; staged safety is not a global production quota guarantee. |
| Release/compatibility | Approved independent production artifact with actual exit 0, credential-boundary/410/off-flag inspection, realistic schema/READ COMMITTED and full authenticated isolated generation/readback still required. Local schema/auth and provider fakes are not that end-to-end certification. |
| Audit | Missing Steps 314AV–314AW audits, dependency reconciliation and existing full-project lint debt remain external gates. |
| Replacement scheduler | Must remain disabled until separately approved isolated native-event verification and activation. Source-only off configuration does not prove external production schedules are inactive. |

**GO:** staged review and isolated verification only. **NO-GO:** every production action and retry/scheduler activation. Exact deployment order and per-action prerequisites remain in `cutover-checklist.md`; no action is authorized by this report. Rollback retains hardened grants/RPCs, owner-wide accounting and all holds, uses only a 410-compatible artifact, and never reactivates the unsafe heartbeat. Optional down-SQL parsed/executed locally inside a transaction ending in ROLLBACK, **exit 0**; 12 RPCs and the 25 fixture rows remain. No production rollback certification.

---

## Historical Step 315E evidence (superseded by Step 315F above)

# Step 315E — Staged authorization repair: final local verification

Verified **2026-12-02T04:42:36Z**. **GO for staged local review; NO-GO for every production action or retry activation.** This section supersedes security/readiness claims in the historical Step 315B–315D sections below. The resumed work completes the previously unrun 315E tests and documentation; it does not execute a cutover.

## Exact migration changes

Canonical SQL: `review-migration.sql`; complete pre-315E-to-current patch: `step-315e-migration.diff`; SHA-256 **`d9080f0534d16bd2fcf36842b2ddee091171218d392f6c91907de5cca2ebf99c`**.

1. Remove existing policies on `public.openai_usage` and `public.ai_retry_queue`; revoke **table AND column-level** privileges from PUBLIC, anon and authenticated; grant authenticated SELECT only and service_role ALL; enable RLS; recreate only owner SELECT policies. Historical owner writes and synthetic legacy column grants are both blocked.
2. Retain the three staged tables (`retry_controls`, `retry_usage_reservations`, `retry_packet_leases`), five additive queue columns, owner-read RLS, explicit grants and default-disabled controls. No controls, queue or usage rows are seeded or backfilled by the candidate.
3. All **12** `retry_*` SECURITY DEFINER functions set `search_path = public, pg_temp`, revoke PUBLIC/anon EXECUTE, and validate ownership through `retry_assert_user` or a trusted service-role guard. The helper is service-role-only; nested calls work under the definer owner. Only `retry_reserve_usage`, `retry_enqueue`, `retry_remove`, and `retry_resume` are executable by authenticated users; all 12 are executable by service_role.
4. Add `retry_record_usage(uuid,jsonb)`: service-role-only append, batches of 1–2 rows, permitted usage kinds, bounded/nonnegative values and owner checks for referenced jobs, resumes and covers. User IDs/timestamps/record IDs are set by SQL rather than accepted as arbitrary row fields. No browser-accessible usage certification endpoint exists.
5. Restrict `retry_finish_usage`, packet lock/unlock, claim, finish and lease recovery to service_role. Authenticated users cannot certify provider results, change leases, or call claim/finish directly. `retry_finish_usage` locks the reservation and logs each result once; failed/unknown reservations conservatively retain quota. Usage append and finalization take the same owner/current-UTC-day advisory lock as new reservations, preventing interleaving evidence transitions from opening extra slots.
6. Add owner-scoped `retry_enqueue`: validates job owner, kind/status/reason/max bounds, schedules 15 minutes ahead, never resets attempts/history/leases, refuses rearming completed/retrying/paused/failed/removed/exhausted/leased entries. `retry_remove` **tombstones** a non-active, unleased row instead of deleting it; preserves attempts and prior history, appends a removal event, prevents delete/recreate quota-history bypass. Removed rows cannot be re-enqueued or claimed. `retry_resume` requires enabled controls and no outstanding packet lease and does not reset attempts or change leased entries.
7. Preserve daily advisory transaction locking (per owner/UTC date), 25 resumes and 25 covers/day including prior successful evidence and pending/failed reservations; retain `FOR UPDATE SKIP LOCKED`, due/max/paused gating, batch <=3, 900-second token fencing and unknown-outcome pause behavior.

## Application compatibility and file-by-file scope

| File | Step 315E change |
|---|---|
| `docs/retry-repair/review-migration.sql` | Complete staged authorization repair above; never placed in an automatically applied directory. |
| `src/lib/usage-log.server.ts` | Server-only validated usage append; lazy privileged import; only missing-RPC PGRST202 permits pre-migration logging fallback using the caller client, never permission errors. |
| `src/lib/resume-generation.server.ts` | Legitimate saved resume/cover generation uses trusted logging/certification; after schema availability, **atomic reservations apply even with retry flags off**; flags off + absent RPC alone retain pre-migration legacy generation. No automatic retry is activated. |
| `src/lib/retry-database.server.ts` | Review RPC typings; service-only finish/packet lock/unlock; missing-schema compatibility only while execution is disabled; permission/limit failures fail closed. |
| `src/lib/retry-queue.functions.ts` | Auth middleware and owner context retained; narrow enqueue/remove/resume RPCs; trusted processor only after authentication; remove additionally blocked while flags off; removed rows omitted from monitoring; legacy direct enqueue fallback only on absent RPC. |
| `src/lib/packet-generation.server.ts` | Interview-prep usage appended through trusted logger; existing validation/manual-review flow retained. |
| `src/lib/intelligence.functions.ts` | Company-enrichment logging uses trusted server helper. |
| `src/lib/outcome-learning.functions.ts` | Weekly recommendation logging uses trusted server helper. |
| `src/lib/outcomes.functions.ts` | Follow-up success/failure logging uses trusted server helper. |
| `tests/retry-fixture.sql` | Local fake owner policies/table+column grants, artifacts, 25 fixed pre-migration rows and full original-row snapshots. |
| `tests/retry-security.test.py` | Ten authorization/integrity checks, including anonymous/missing identity, both write privilege layers, trusted operations, tombstone recreation attack and full-row preservation. |
| `tests/retry-database.test.py` | Thirteen local cap/claim/lease/finish/resume tests, including default-disabled control protection and concurrent finalization. |
| `tests/retry-independent.test.py` | Seven independent checks; prior exploit reproductions now assert denial; 100 mixed requests and 24 concurrent claim workers. |
| `tests/usage-log.test.ts` | Four fake logging/compatibility/fail-closed/runtime-forgery tests. |
| `tests/resume-generation.test.ts` | Seven actual-helper fake-provider tests for saved output, flags-off atomic enforcement, absent-schema compatibility, limit/permission/auth ownership failures and failed provider certification. |
| `vitest.retry.config.ts` | Standalone test configuration, max two workers; avoids loading application build/deploy plugins. |
| `AGENTS.md` | Records atomic enforcement and tombstone architecture rules. |
| `roadmap.md` | Marks staged authorization verification complete; production/audit/build gates remain open. |
| `review-report.md`, `cutover-checklist.md`, `rollback-plan.md`, `verification-results.txt`, `step-315e-migration.diff` | Current evidence, exact SQL, corrected release prerequisites and safe rollback. |

No repair-specific edits to package.json, managed auth/types files, active wrangler config, deployment settings, production schedules or production database. Managed package/config updates since the original security audit are not certified by that historical audit.

## Actual test results

**54 targeted tests PASS:** 10 security + 13 database + 7 independent PostgreSQL + 24 Vitest (6 policy, 7 processor, 4 logging, 7 generation). Each suite exited **0**. PostgreSQL **17.12**, Unix socket `/tmp/retry-pg`, port **55439**, no TCP listener, fake rows only. Candidate SQL applied transactionally to a fresh disposable cluster; application process flags were changed only inside fake tests and restored/isolated by the runner. No real AI/provider request or application submission.

- Forged/edited/deleted usage: denied; 25 successful records remain and still prevent another reservation.
- Queue inserts, resets, history rewrites, lease edits and deletes: denied. Authorized removal retains the original row/attempts and prevents recreation. Owner SELECT remains; foreign-owner SELECT returns 0.
- Foreign-user RPCs, anonymous calls, authenticated calls without identity and authenticated attempts to execute trusted result/lease/processor RPCs: denied.
- Daily contention: **100 requests / 32 threads**, alternating authenticated and service-role database callers: **exactly 25 accepted**. Prior 25 resume OR cover successes independently block further reservations. A further 125-request contention test concurrently finalizes 25 reservations and requests 100 more: zero extra accepted slots, exactly 25 reservations and 50 successful usage rows. Finish idempotency retains exactly two usage rows.
- Queue contention: **24 workers / 36 due rows**, all 36 claimed exactly once, attempts increased once; SKIP LOCKED selects the other row in <1 second while another row is locked for 2 seconds. Wrong/expired tokens and incomplete packet artifacts do not complete a row.
- Real generation helper against fakes: saves resume and cover, certifies once via trusted RPC, no direct usage table writes when the schema exists, even with retries disabled; limits/permissions/missing ownership cause **zero provider calls**. Provider failure records unsuccessful usage rather than completion. This is not a real-provider or production HTTP end-to-end test.
- Preservation after all local suites: **25 fixed preexisting rows, attempts sum 0, all original fields identical**, including every history entry and timestamp. Original and post-migration legacy-field hashes both **`f705a0a1b51c48dea4989117c5a94555`**; five new columns have NULL/0 defaults. Full JSON equality is asserted, not just a hash.
- Focused ESLint: **exit 0, 0 errors, 0 warnings** on changed authorization helpers, generation/queue files and TS tests/config. An initial 20 formatting findings were corrected. Broad `eslint .` was terminated by the command timeout (129 seconds); no completed ESLint exit code/count exists for that run. Historical 5,439 errors/45 warnings and 80 unique dependency advisories belong to Step 315B, **not a fresh current result**.
- Automatic preview: latest observed **2026-12-02T04:35:08Z build OK**. Separate production build: **NOT RUN, exit code N/A** because workspace rules prohibit manual app builds/typechecks. No published Worker artifact, credential-free bundle proof or scheduled-event deployment verification is available.

Exact commands/output are preserved in `verification-results.txt`. The optional 12-function down-SQL also parsed/executed successfully inside a disposable transaction ending in ROLLBACK (exit 0); schema and all 25 original-field snapshots remained intact. This is not a production rollback certification. First local run exposed a test fixture error (enqueue is intentionally due in 15 minutes); the test now explicitly makes only its fake row due. Final fresh-cluster runs include column grant attacks and all pass.

## Production preservation and remaining blockers

**No production SQL/read/write tool, schedule action, deploy/publish, provider call, retry execution or record reset was performed in this resumed step.** All tests use disposable data, not any of the actual 25 queue records. This establishes that this work did not change those records; it does **not** freshly certify they are unchanged globally. Last investigation found the independent legacy job 1 active and mutating history. No production snapshot was collected now, so production immutability and current row count remain unverified.

| Severity / gate | Current status |
|---|---|
| S1 High: user-writable usage evidence | **Closed in locally tested candidate; still unresolved in production until separately approved application.** |
| S2 High: user-writable retry attempts/history/leases | **Closed in locally tested candidate, including remove/recreate; still unresolved in production.** |
| S3 High: legacy shared-token mutating heartbeat | Source retirement exists, but production pause/410 release/clean observation remain separately authorized prerequisites. No global scheduler inactivity claim. |
| Medium: unbounded history/unknown provider outcomes | Legacy history growth is not stopped; abandoned work remains paused for inspection, not replayed. No history truncation or reservation resets. |
| Release gate: production build/bundle | Independent build artifact with exit 0 and isolated Worker verification still required; automatic preview success is insufficient. |
| Compatibility gate | SQL dependency/grant inventory against a fresh production snapshot, full authorized isolated app smoke and rollback artifact supporting the hardened RPCs still needed. Local fixture intentionally simplifies auth/artifact schema. |
| Audit gate | Steps 314AV–314AW documents absent; prior dependency advisories/full-project lint debt remain; broad current lint timed out. No unrelated package repairs authorized. |
| Replacement activation gate | Flags remain off, active wrangler has no crons, controls default disabled; separate approval and isolated scheduled-event dry run required. |

## GO / NO-GO and rollback

- **GO:** commit staged repair and evidence for review; repeat local fake-data tests.
- **NO-GO:** production pause, publish, migration, unschedule, restoring any rows or scheduler activation. Each requires explicit approval and the prerequisites in `cutover-checklist.md`.
- Updated sequence: approved isolated build evidence -> private backup -> approved pause job 1 -> drain in-flight heartbeat and prove 60 minutes no writes -> approved 410/hardened-app release with flags off -> approved exact migration -> refresh types and isolated/live read-only smoke -> 24-hour integrity observation -> approved permanent unschedule. Replacement scheduler remains a separate, disabled release.
- Rollback keeps job 1 paused/absent, retains hardened privileges and RPCs, uses only a 410-compatible application artifact. Do not restore a legacy app that needs user writes. Optional schema withdrawal drops all 12 staged RPCs but **never restores client write grants or owner-write policies**; it is a destructive, separately approved procedure, not a compatibility rollback. See `rollback-plan.md`.

---

## Historical Step 315B–315D evidence (superseded where noted above)

# Step 315B — Independent Final Verification

Verification date: 2026-11-11 UTC. Immutable comparison: pre-Step-315 `9140dbd` → staged Step-315 `15e46174f6cd70f3998aa2224ccb453e9022c080`. Do not use moving HEAD as the baseline; the workspace creates commits during verification.

## Verdict: HOLD — not independently ready for activation

No new product features, application behavior fixes, production deployment, production migration, queued-retry execution, attempt reset or scheduler activation were performed in Step 315B. Only verification tests, evidence documents and roadmap/report were added/updated. **It is not accurate to say all queue data remained unchanged or all production scheduling is inactive.** Existing production automation is active and changed history during the read-only checks. No workaround or unauthorized fix was applied.

## Verification matrix
| Check | Actual result |
|---|---|
| Atomic queue claims | PASS locally: 24 concurrent workers, 36 distinct queue rows, no duplicates, each attempt increased once. Separate locked-row test proves SKIP LOCKED returns another row without waiting for a 2-second lock. |
| Daily quota contention | PASS for cooperative callers: 100 mixed authenticated/service-role requests, 32 threads, exactly 25 accepted reservations. Existing 25 successful resumes or covers also block service-role requests. End-to-end tamper-proof enforcement FAILS; see blockers. |
| Existing queue preservation | 25 records retained; all quota_limited; sum of attempts remains 0. Full-row fingerprint changed due to existing live heartbeat. |
| Authentication | Signed-out /ai-queue redirects to /auth; authenticated readback shows 25 rows, retry/remove controls disabled; no runtime errors or mobile overflow. |
| Ownership isolation | Local foreign-owner claims/finish/reservation rejected; controls owner read works, other-owner read returns 0; anonymous claim denied. Live tables have RLS and auth.uid() owner policies. |
| Privileged execution protection | Service-role job/owner mismatch denied; native handler double flag gate and lazy privileged import. No credentials logged, returned or written into documents. Usage certification and client-write privileges remain security blockers. |
| Targeted tests | 13 Vitest + 11 existing SQL + 7 independent local checks executed successfully. Two independent checks successfully reproduce unsafe behavior, **not** safety passes. |
| Focused lint | Exit 0, retry core/wrappers/entry/retired hook and TypeScript tests. |
| Full lint | Exit 1, 5,439 errors / 45 warnings. Pre-315: 5,719 errors / 45 warnings. 164 unmatched new formatting findings; no unmatched new non-format findings. |
| Separate production build | **NOT RUN; actual exit code: N/A (no process launched).** Workspace instruction prohibits manual app builds/typechecks. Latest automatic validation says build OK, but is not a separate production build. |
| Native cron in production artifact | UNVERIFIED: no dist/.output production artifact exists; build blocked above. Review JSONC contains */15 * * * * with both flags false; active wrangler.jsonc has no triggers. Cannot claim cron is in build output. |
| Production cron inactive | New native cron was not activated by this work. Existing database cron job 1 is active every 15 minutes and targets the legacy retry hook. Total production scheduling is therefore NOT inactive. Native provider deployment settings cannot be independently read here. |

## Production preservation evidence (read-only)
- Initial read around 06:58 UTC: 25 records, all `quota_limited`, all `retry_attempts=0`; complete-row MD5 fingerprint `d86649d644130840338bec139b4b94af`. Latest updated_at: `2026-11-11T06:30:02.225585Z`.
- After 07:00 UTC: 25 records, all `quota_limited`, sum of attempts 0; complete-row fingerprint `8c74eb2fc27519819a5c3615e9fc8afc`; latest updated_at `2026-11-11T07:00:04.264470Z`; 21,593 total history events.
- Repeat at approximately 07:02 UTC matched the latter fingerprint. This proves mutation occurred during verification, not that the records were lost or attempts reset. Historical whole-row snapshots from before Step 315 are unavailable; cannot certify unchanged since that earlier stage.
- Read-only cron inspection: job 1, schedule `*/15 * * * *`, active true, legacy-hook target true, command fingerprint `063238bde8513321e8b7a60d6d1a7dbe`. Destination/auth material not printed. This strongly attributes the timed history changes to the existing heartbeat; no provider/packet execution was triggered by verification.
- Live `retry_controls` and `retry_claim(uuid,uuid,integer,integer)` are absent. The candidate schema was NOT applied. No live migration/data-write/cron-change tool was called.

## Complete Step 315 file-by-file change inventory
71 files, 3,071 added / 1,372 removed lines, including generated and managed changes (not all handwritten retry work). No changed file is intentionally omitted; secret configuration values are excluded.

| File | + / − lines | Change |
|---|---:|---|
| `.env` | 1 / 0 | Managed configuration: added server project-name variable only; values intentionally omitted. No activation flag introduced. |
| `.lovable/north-star/north-star.md` | 9 / 0 | Private goal/metric metadata; no retry behavior. |
| `AGENTS.md` | 5 / 0 | Architecture constraints for server-only helpers, staged schema/cron, atomic enforcement and disposable tests. |
| `bun.lock` | 261 / 233 | 261 added / 233 removed lines; complete dependency/integrity diff provided separately. |
| `docs/retry-repair/change-plan.md` | 30 / 0 | Exact staged repair plan and restrictions. |
| `docs/retry-repair/review-migration.sql` | 204 / 0 | 204-line unapplied additive schema/RPC candidate; full SQL reproduced below. |
| `docs/retry-repair/review-report.md` | 78 / 0 | Original Step 315 report, superseded by this independent report. |
| `docs/retry-repair/wrangler.review.jsonc` | 15 / 0 | Review-only 15-minute native cron proposal with both flags false. |
| `package.json` | 5 / 5 | Five version declarations changed; scripts and dependency names unchanged. |
| `roadmap.md` | 9 / 0 | Repair task list and blocked approval gates. |
| `src/integrations/supabase/client.ts` | 2 / 1 | Generated preview session storage hookup; API configuration unchanged. |
| `src/integrations/supabase/previewAuthStorage.ts` | 144 / 0 | Generated trusted-editor session broker with constrained target/reply origins and local-storage fallback. |
| `src/integrations/supabase/types.ts` | 10 / 10 | Generated conditional-generic parenthesization only; no retry schema added. |
| `src/lib/applications.functions.ts` | 2 / 2 | Approval calls internal packet helper with authenticated client/owner, not RPC stub. |
| `src/lib/generation-contracts.ts` | 42 / 0 | Reusable validated resume inputs/outputs and interview-preparation contract. |
| `src/lib/packet-generation.server.ts` | 357 / 0 | Internal owner-scoped packet helper; lease, cache, prep generation/persistence, manual-review readback. |
| `src/lib/packet-quality.ts` | 41 / 0 | Browser-safe deterministic packet quality and confidence scoring extracted. |
| `src/lib/packet.functions.ts` | 56 / 292 | Authenticated thin generation wrapper and existing manual decision/read operations. |
| `src/lib/page-metadata.ts` | 13 / 0 | Shared app-specific leaf metadata helper. |
| `src/lib/resume-generation.server.ts` | 422 / 0 | Internal owner-scoped resume/cover generation; repaired reservation path plus legacy flag-off path. |
| `src/lib/resume.functions.ts` | 4 / 228 | Thin authenticated wrapper delegates to internal resume helper. |
| `src/lib/retry-database.server.ts` | 176 / 0 | Review RPC types, fail-closed reservations, packet locks, readback and claim validation. |
| `src/lib/retry-policy.ts` | 38 / 0 | 25/day constants, batch 3, 900-second lease, delays and error classification. |
| `src/lib/retry-processor.server.ts` | 73 / 0 | Flag gate, recovery, single-at-a-time bounded claims, generation and token-fenced finish. |
| `src/lib/retry-queue.functions.ts` | 122 / 105 | Authenticated queue reads/metrics, processor wrappers, eligible rearm without attempt reset, explicit resume. |
| `src/lib/retry-scheduled.server.ts` | 10 / 0 | Double-flag dry-run guard; trusted scheduled execution lazily loads privileged client. |
| `src/lib/smart-apply.functions.ts` | 3 / 2 | Browser-safe quality import; generation calls internal packet helper. |
| `src/routeTree.gen.ts` | 316 / 306 | Generated router tree updated/reformatted after dependency change; not manually edited. |
| `src/routes/__root.tsx` | 3 / 2 | Router ErrorComponentProps compatibility and safe error narrowing; existing auth logic unchanged. |
| `src/routes/admin-recovery.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/ai-queue.tsx` | 257 / 81 | Approval freeze banner, disabled retry/remove controls, duration/cost/lease metrics and leaf metadata. |
| `src/routes/analytics.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/api/public/hooks/retry-queue.ts` | 7 / 69 | Legacy unauthenticated mutating heartbeat replaced in source by non-mutating HTTP 410. |
| `src/routes/ats.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/auth.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/batches.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/case-study.tsx` | 1 / 0 | Public leaf: adds Twitter card metadata only; existing content/canonical unchanged. |
| `src/routes/companies.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/company-intelligence.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/demo.tsx` | 1 / 0 | Public leaf: adds Twitter card metadata only; existing content/canonical unchanged. |
| `src/routes/engagement.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/executive.tsx` | 2 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/follow-ups.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/high-probability.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/index.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/legitimacy.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/monitoring.tsx` | 2 / 0 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/onboarding.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/outcomes.tsx` | 2 / 6 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/packet.$jobId.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/pipeline.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/portfolio.tsx` | 1 / 0 | Public leaf: adds Twitter card metadata only; existing content/canonical unchanged. |
| `src/routes/queue.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/recruiters.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/reset-password.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/resume-diff.tsx` | 3 / 1 | Optional search parameter type compatibility and leaf metadata. |
| `src/routes/resume-variants.tsx` | 2 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/resume.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/review.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/safe-auto-submit.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/sandbox.tsx` | 1 / 0 | Public leaf: adds Twitter card metadata only; existing content/canonical unchanged. |
| `src/routes/settings.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/smart-apply.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/sources.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/system.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/routes/tracker.tsx` | 3 / 1 | Leaf app-specific title/description/Open Graph/Twitter metadata; no page redesign. |
| `src/server.ts` | 12 / 1 | Native scheduled handler added behind two flags; fetch/error wrapper preserved. |
| `tests/retry-database.test.py` | 118 / 0 | 11 disposable PostgreSQL tests; no production connection. |
| `tests/retry-fixture.sql` | 15 / 0 | Minimal fake roles/auth/artifact tables for isolated SQL testing. |
| `tests/retry-policy.test.ts` | 37 / 0 | Six concrete retry-policy/contract tests. |
| `tests/retry-processor.test.ts` | 81 / 0 | Seven fake-provider orchestration/freeze tests. |

### Step 315B verification-only additions/updates
- `docs/retry-repair/review-report.md`: this final independent report, complete candidate SQL and blockers.
- `docs/retry-repair/rollback-plan.md`: operational rollback and optional complete down SQL; not executed.
- `docs/retry-repair/package-update.diff`: complete package.json/bun.lock patch from pinned baseline.
- `docs/retry-repair/lockfile-changes.md`: every added/removed/version-changed lock entry.
- `docs/retry-repair/lint-comparison.md`: complete per-file baseline/current lint counts.
- `docs/retry-repair/verification-results.txt`: actual test/lint/build status summary.
- `docs/retry-repair/dependency-audit.json`: raw current advisory result, no credentials.
- `docs/retry-repair/dependency-audit-before.json`: raw pinned-baseline advisory result.
- `tests/retry-independent.test.py`: local stress checks and security reproductions; fake records only.
- `roadmap.md`: marks verification complete and names unresolved approval/verification gates.

## Package security update review
Five declaration changes, no scripts or package names changed:
| Package | Before | After |
|---|---|---|
| @tanstack/react-router | ^1.168.25 | 1.170.41 |
| @tanstack/react-start | ^1.167.50 | 1.168.60 |
| @tanstack/router-plugin | ^1.167.28 | 1.168.42 |
| nitro | 3.0.260429-beta | 3.0.260603-beta |
| @lovable.dev/vite-tanstack-config | 2.3.1 | 2.26.5 |

The prior summary mentioned three TanStack updates but the actual patch also updates Nitro and the shared Vite configuration package. Lock entries: 733 → 747, 127 added, 113 removed, 36 version-changed common keys. Some add/remove keys reflect nested resolver deduplication, not 127 independent new products. Entire integrity/dependency-edge patch is in `package-update.diff`; complete entry table in `lockfile-changes.md`. Important changes include seroval 1.5.4 → 1.6.7, router/start cores, devtools tooling and OXC parser bindings; unrelated unchanged libraries remain.

`bun audit --json` current exit **1**; baseline exit **1**. Unique (package, advisory URL, severity) findings: 91 → 80, no newly unmatched advisory, 11 removed; current 33 high / 33 moderate / 14 low, zero critical in this audit. Raw results contain repeated advisories across package variants (86 raw entries), so do not confuse raw with unique counts. Removed findings include critical TanStack server and seroval issues. This is an improvement, **not a clean security audit or proof of production exploitability**. Dependency scanning is advisory; Worker bundle reachability remains unverified.

| Package | Unique advisories | Highest severity |
|---|---:|---|
| `@babel/core` | 1 | low |
| `baseline-browser-mapping` | 1 | moderate |
| `brace-expansion` | 7 | high |
| `browserslist` | 2 | high |
| `dompurify` | 13 | high |
| `esbuild` | 1 | low |
| `fflate` | 1 | moderate |
| `js-yaml` | 4 | high |
| `minimatch` | 1 | moderate |
| `nanoid` | 3 | high |
| `postcss` | 3 | high |
| `sharp` | 3 | high |
| `source-map-js` | 1 | high |
| `undici` | 29 | high |
| `vite` | 7 | high |
| `ws` | 2 | high |
| `zod` | 1 | high |

Hashes (SHA-256):
- package.json `8a1b6de468cc4be349b78446dfd61c0d0f57db53b93b2ec9f9e269ecda1c2b8f`
- bun.lock `cd9a1e8adcc4e82e3f9b7e8fe2680a2d90931ff0750ca3a1a95db41455c85782`
- active wrangler.jsonc `44a244a3817413d9641b9d4fde8bfdd7d3293e26db5a39b5cee7aa946e51a163` (unchanged)
- review wrangler JSONC `175956c904df2549251183ef419b917ac716366d1e972e4cdaf5084564064320`

## Test details and limitations
- `bunx vitest run tests/retry-policy.test.ts tests/retry-processor.test.ts`: exit 0, 13 pass; provider helper mocked, no paid calls. Includes freeze, due gating, batch 3, failed prep, quota stop, lost lease, scheduled flag-off dry run.
- `python3 tests/retry-database.test.py`: exit 0, 11 pass on disposable PostgreSQL 17.11 at `/tmp/retry-pg:55439`, never the managed production database. Includes advisory-lock limits, due claims, ownership/RLS, token fencing, persisted prep requirement, abandoned leases and single flight.
- `python3 tests/retry-independent.test.py`: seven local checks; checks 5 safe properties and reproduces 2 unsafe properties. Multi-row queue test uses distinct jobs to obey the real unique constraint. Initial fixture failed because it reused a job; fixture corrected, application SQL unchanged.
- Local fixture simplifies artifact tables/auth functions. No full provider-success packet workflow or published Worker scheduled event was independently executed. The existing orchestration prep test mocks the whole helper; contract and SQL checks validate prep failure separately, not a full provider integration.
- Focused ESLint: exit 0. Full `bunx eslint . --format json`: exit 1. Same current tooling/rules used on immutable pre315 source; no baseline dependency installation performed.
- Full lint: 4,820 formatting, 603 explicit-any, 14 no-empty, 1 prefer-const, 1 no-unused-expressions, 2 parser findings (Python files); warnings 31 hook dependencies / 12 refresh / 2 formatting. The old 5,415-error report was not reproduced; actual current is 5,439. New unmatched 164 findings all formatting; includes 42 managed/generated-file findings and metadata additions in existing pages. Detailed per-file counts in `lint-comparison.md`. Baseline attribution uses message multiplicities, not proof that each same-text issue is identical code.
- Read-only authenticated browser flow: exit 0, /ai-queue, 25 rows, paused banner, global/row retry disabled, no toast errors/page errors, 390px no document overflow. No controls which write or generate were clicked. Signed-out protection checked first.

## Build and native scheduled execution: explicit unresolved blockers
Requested command is `bun run build` (vite build), but **it was not invoked** because workspace-level instructions forbid manual Lovable app builds or typechecks. Actual independent build exit code is **N/A**, not 0, not an inferred code. Automatic log at `2026-11-11T06:59:05Z`: `build OK`. No independent TypeScript exit code; automatic validation is the only available signal. No production deployment/dry-run workaround attempted.

No local production output was available to inspect, so presence of `scheduled` export and cron metadata in the generated Worker bundle cannot be certified. The source handler exists, and the review proposal is present only outside active deployment paths. Active configuration has **no** cron trigger. It would be misleading to claim both a bundled 15-minute trigger and untouched active configuration without an approved isolated build configuration.

Source also mixes scheduled `env` flags with `process.env` in the processor/lease/resume helpers. Source review cannot prove runtime binding consistency; it needs an isolated Worker event test after an authorized build. No native Cloudflare production settings read was available. Existing database heartbeat is verified active independently of native cron.

## Security review and unresolved blockers (no fixes made)
1. **Usage evidence is caller-writable.** Live openai_usage owner policies permit INSERT/UPDATE/DELETE, and effective authenticated privileges include all CRUD. Thus an owner can erase their 25 successful usage records and obtain another reservation. Reproduced against local fake tables with the same owner-policy privilege pattern. Cooperative concurrency serialization is sound, but “cannot exceed 25 under every execution path” is NOT proven while evidence can be erased.
2. **Authenticated callers can certify results themselves.** Candidate grants authenticated EXECUTE on `retry_finish_usage` and accepts caller-supplied success, tokens/cost and IDs without provider evidence. Local authenticated request with fake success and no saved artifacts writes successful usage. This invalidates strong audit-integrity assurances; fail-closed ownership alone is insufficient.
3. **Review freeze is not server-enforced for all writes.** UI removes/retries disabled and processor blocks generation flag-off, but `removeQueueItem` lacks flag gate and queue owner CRUD remains permitted; `enqueueRetryRow` can rearm eligible existing records. Did not invoke these on production. “No code can mutate existing records during review” is false; no deletion occurred in verification.
4. **Native scheduling not independently bundled/tested.** See build blocker and env/process.env split above. Active legacy database heartbeat already mutates rows; it remains unchanged per user restriction. Preview’s “scheduled execution inactive” describes new processor gating, not total production automation.
5. **Service-role enforcement is not active on production.** Staged functions reject foreign jobs and enforce quota for honest service-role calls; privileged role intentionally bypasses RLS. No credential exposure detected in reviewed code, but client-bundle absence is unverified without artifact. Owner job lookup exists in server-only helpers; wrappers use validated auth context, not client user IDs.
6. **SQL artifact completion check is weaker than full prep contract.** `retry_finish` accepts non-empty JSON brief, not the full prep schema. `validateSavedPacket` checks truthiness; cached resume/cover are selected by existence then validated later. Normal repaired helper validates prep schema, but a direct RPC caller can supply own data. No unsafe completion was triggered on production.
7. **Unknown recovery/cost completeness.** Packet locks deliberately are not stolen when expired, so recovery may require manual inspection. Failure prep logging records automation failure but does not always record provider attempt tokens/cost; total cost may undercount failed/unknown calls. No workaround/refund/reset performed.
8. **Legacy path remains selected flag-off.** It has non-atomic read-then-generate caps and is not protected by the staged reservations. Cannot advertise global quota enforcement as currently deployed.
9. Missing Steps 314AV–314AW audit documents remain an approval blocker. Available history references them but does not contain the audits.
10. Full lint/new formatting debt and 80 unique dependency advisory findings remain; scope prohibits unrelated repair.

New candidate tables each follow CREATE TABLE → explicit authenticated/service_role GRANT → ENABLE RLS → owner SELECT policy. New SECURITY DEFINER RPCs set fixed search_path and revoke PUBLIC EXECUTE; authorization checks are present. These positive properties do not negate blockers 1–3. Public /demo and /case-study auth whitelist is unchanged. No application submission code was added or executed.

## Complete current review-only migration — Step 315F (UNAPPLIED)

Step 315B/315E SQL is superseded by this exact candidate: **393 lines**, SHA-256 `445bfe1aaf9fd67b47f992869d9d53a409919fdfd074803e603ced772e7f0a0d`. Canonical file: `docs/retry-repair/review-migration.sql`; Step 315E-to-F patch: `step-315f-migration.diff`. Never placed in an automatically applied path; no production application is authorized.

```sql
-- REVIEW ONLY. Do not apply to the shared production backend before approval.
-- Step 315F: preserves existing rows; no INSERT/UPDATE/DELETE touches existing queue or usage data.

-- Close direct client write paths. Owner SELECT access remains through RLS.
DO $$
DECLARE p RECORD; t RECORD;
BEGIN
  FOR p IN
    SELECT schemaname, tablename, policyname
    FROM pg_policies
    WHERE schemaname = 'public' AND tablename IN ('openai_usage', 'ai_retry_queue')
  LOOP
    EXECUTE format('DROP POLICY %I ON %I.%I', p.policyname, p.schemaname, p.tablename);
  END LOOP;
  -- Table REVOKE alone does not revoke pre-existing column-level grants.
  FOR t IN
    SELECT table_name,string_agg(quote_ident(column_name),',' ORDER BY ordinal_position) AS columns
    FROM information_schema.columns
    WHERE table_schema='public' AND table_name IN ('openai_usage','ai_retry_queue')
    GROUP BY table_name
  LOOP
    EXECUTE format('REVOKE ALL (%s) ON TABLE public.%I FROM PUBLIC, anon, authenticated',t.columns,t.table_name);
  END LOOP;
END $$;
REVOKE ALL ON TABLE public.openai_usage FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.ai_retry_queue FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.openai_usage TO authenticated;
GRANT SELECT ON TABLE public.ai_retry_queue TO authenticated;
GRANT ALL ON TABLE public.openai_usage TO service_role;
GRANT ALL ON TABLE public.ai_retry_queue TO service_role;
ALTER TABLE public.openai_usage ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ai_retry_queue ENABLE ROW LEVEL SECURITY;
CREATE POLICY openai_usage_owner_read ON public.openai_usage
  FOR SELECT TO authenticated USING (auth.uid() = user_id);
CREATE POLICY ai_retry_queue_owner_read ON public.ai_retry_queue
  FOR SELECT TO authenticated USING (auth.uid() = user_id);

CREATE TABLE public.retry_controls (
  user_id uuid PRIMARY KEY,
  enabled boolean NOT NULL DEFAULT false,
  paused boolean NOT NULL DEFAULT false,
  pause_reason text,
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.retry_controls TO authenticated;
GRANT ALL ON public.retry_controls TO service_role;
ALTER TABLE public.retry_controls ENABLE ROW LEVEL SECURITY;
CREATE POLICY retry_controls_owner_read ON public.retry_controls FOR SELECT TO authenticated USING (auth.uid() = user_id);

CREATE TABLE public.retry_usage_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  job_id uuid,
  usage_day date NOT NULL DEFAULT (now() AT TIME ZONE 'UTC')::date,
  status text NOT NULL DEFAULT 'reserved' CHECK (status IN ('reserved','succeeded','failed')),
  result jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz
);
GRANT SELECT ON public.retry_usage_reservations TO authenticated;
GRANT ALL ON public.retry_usage_reservations TO service_role;
ALTER TABLE public.retry_usage_reservations ENABLE ROW LEVEL SECURITY;
CREATE POLICY retry_usage_owner_read ON public.retry_usage_reservations FOR SELECT TO authenticated USING (auth.uid() = user_id);
CREATE INDEX retry_usage_day ON public.retry_usage_reservations(user_id, usage_day);

CREATE TABLE public.retry_packet_leases (
  user_id uuid NOT NULL,
  job_id uuid NOT NULL,
  token uuid NOT NULL,
  expires_at timestamptz NOT NULL,
  PRIMARY KEY(user_id, job_id)
);
GRANT SELECT ON public.retry_packet_leases TO authenticated;
GRANT ALL ON public.retry_packet_leases TO service_role;
ALTER TABLE public.retry_packet_leases ENABLE ROW LEVEL SECURITY;
CREATE POLICY retry_packet_owner_read ON public.retry_packet_leases FOR SELECT TO authenticated USING (auth.uid() = user_id);

ALTER TABLE public.ai_retry_queue ADD COLUMN lease_token uuid;
ALTER TABLE public.ai_retry_queue ADD COLUMN lease_expires_at timestamptz;
ALTER TABLE public.ai_retry_queue ADD COLUMN started_at timestamptz;
ALTER TABLE public.ai_retry_queue ADD COLUMN duration_ms bigint;
ALTER TABLE public.ai_retry_queue ADD COLUMN estimated_cost_cents numeric NOT NULL DEFAULT 0;

-- Shared authorization inside every SECURITY DEFINER RPC, including service-role calls.
CREATE FUNCTION public.retry_assert_user(p_user uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF p_user IS NULL OR (auth.role() <> 'service_role' AND auth.uid() IS DISTINCT FROM p_user) THEN
    RAISE EXCEPTION 'Unauthorized retry owner' USING ERRCODE = '42501';
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.retry_assert_user(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_assert_user(uuid) TO service_role;

-- Trusted server-only usage append. Callers cannot supply IDs, timestamps or user_id.
CREATE FUNCTION public.retry_record_usage(p_user uuid, p_rows jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_count integer;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Trusted server role required' USING ERRCODE = '42501'; END IF;
  PERFORM public.retry_assert_user(p_user);
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'Usage enforcement requires READ COMMITTED' USING ERRCODE = '25000';
  END IF;
  -- Owner-wide, not owner/day: late results and midnight transitions serialize too.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_user::text || ':usage', 0));
  IF jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 2 THEN
    RAISE EXCEPTION 'Usage batch must contain one or two rows';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_rows) AS r(
      kind text, success boolean, model text, error text, prompt_tokens integer,
      completion_tokens integer, estimated_cost_cents numeric, match_score integer
    )
    WHERE kind IS NULL OR success IS NULL OR length(kind) > 100
      OR NOT (kind ~ '^(resume|cover_letter|interview_prep|weekly_outcome_recs|company_enrichment|followup_[a-z_]+)$')
      OR length(model) > 100 OR coalesce(prompt_tokens, 0) < 0 OR coalesce(completion_tokens, 0) < 0
      OR coalesce(estimated_cost_cents, 0) < 0 OR (match_score IS NOT NULL AND match_score NOT BETWEEN 0 AND 100)
  ) THEN RAISE EXCEPTION 'Invalid usage record'; END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_rows) AS r(job_id uuid)
    LEFT JOIN public.job_listings j ON j.id = r.job_id AND j.user_id = p_user
    WHERE r.job_id IS NOT NULL AND j.id IS NULL
  ) THEN RAISE EXCEPTION 'Usage job not found'; END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_rows) AS r(resume_version_id uuid)
    LEFT JOIN public.resume_versions rv ON rv.id = r.resume_version_id AND rv.user_id = p_user
    WHERE r.resume_version_id IS NOT NULL AND rv.id IS NULL
  ) THEN RAISE EXCEPTION 'Usage resume not found'; END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_rows) AS r(cover_letter_id uuid)
    LEFT JOIN public.cover_letters cl ON cl.id = r.cover_letter_id AND cl.user_id = p_user
    WHERE r.cover_letter_id IS NOT NULL AND cl.id IS NULL
  ) THEN RAISE EXCEPTION 'Usage cover letter not found'; END IF;

  INSERT INTO public.openai_usage(
    user_id, job_id, kind, model, success, error, prompt_tokens, completion_tokens,
    estimated_cost_cents, resume_version_id, cover_letter_id, match_score, created_at
  )
  SELECT p_user, r.job_id, r.kind, r.model, r.success, left(r.error, 500),
    coalesce(r.prompt_tokens, 0), coalesce(r.completion_tokens, 0),
    coalesce(r.estimated_cost_cents, 0), r.resume_version_id, r.cover_letter_id, r.match_score, clock_timestamp()
  FROM jsonb_to_recordset(p_rows) AS r(
    job_id uuid, kind text, model text, success boolean, error text,
    prompt_tokens integer, completion_tokens integer, estimated_cost_cents numeric,
    resume_version_id uuid, cover_letter_id uuid, match_score integer
  );
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END $$;
REVOKE ALL ON FUNCTION public.retry_record_usage(uuid,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_record_usage(uuid,jsonb) TO service_role;

CREATE FUNCTION public.retry_reserve_usage(p_user uuid, p_job uuid DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_day date;
  v_since timestamptz;
  v_resumes integer; v_covers integer; v_reserved integer; v_id uuid;
BEGIN
  PERFORM public.retry_assert_user(p_user);
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'Usage enforcement requires READ COMMITTED' USING ERRCODE = '25000';
  END IF;
  IF p_job IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.job_listings WHERE id = p_job AND user_id = p_user) THEN
    RAISE EXCEPTION 'Job not found';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_user::text || ':usage', 0));
  -- Read the real UTC day after waiting for the lock, not transaction start time.
  v_day := (clock_timestamp() AT TIME ZONE 'UTC')::date;
  v_since := v_day::timestamp AT TIME ZONE 'UTC';
  SELECT count(*) INTO v_resumes FROM public.openai_usage WHERE user_id=p_user AND kind='resume' AND success AND created_at>=v_since;
  SELECT count(*) INTO v_covers FROM public.openai_usage WHERE user_id=p_user AND kind='cover_letter' AND success AND created_at>=v_since;
  -- No TTL/refund: old pending and failed/unknown provider outcomes retain capacity.
  -- Queue/packet lease expiry never proves an AI request stopped running.
  SELECT count(*) INTO v_reserved FROM public.retry_usage_reservations WHERE user_id=p_user AND status <> 'succeeded';
  IF v_resumes + v_reserved >= 25 OR v_covers + v_reserved >= 25 THEN
    RAISE EXCEPTION 'DAILY_LIMIT: 25 resumes and 25 cover letters per user per UTC day';
  END IF;
  INSERT INTO public.retry_usage_reservations(user_id, job_id, usage_day, created_at) VALUES(p_user,p_job,v_day,clock_timestamp()) RETURNING id INTO v_id;
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION public.retry_reserve_usage(uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.retry_reserve_usage(uuid,uuid) TO authenticated,service_role;

-- Only the trusted server can certify provider success and turn a reservation into usage evidence.
CREATE FUNCTION public.retry_finish_usage(p_user uuid, p_reservation uuid, p_result jsonb) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE r public.retry_usage_reservations; v_success boolean := coalesce((p_result->>'success')::boolean,false);
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Trusted server role required' USING ERRCODE = '42501'; END IF;
  PERFORM public.retry_assert_user(p_user);
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'Usage enforcement requires READ COMMITTED' USING ERRCODE = '25000';
  END IF;
  IF p_result IS NULL OR jsonb_typeof(p_result) <> 'object'
    OR jsonb_typeof(p_result->'success') IS DISTINCT FROM 'boolean' THEN
    RAISE EXCEPTION 'Explicit boolean provider result required';
  END IF;
  -- Same owner-wide lock as append/reserve, including previous-day requests.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_user::text || ':usage', 0));
  SELECT * INTO r FROM public.retry_usage_reservations WHERE id=p_reservation AND user_id=p_user FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Reservation not found'; END IF;
  IF r.status <> 'reserved' THEN
    IF r.result IS DISTINCT FROM p_result THEN RAISE EXCEPTION 'Conflicting reservation finalization'; END IF;
    RETURN true;
  END IF;
  PERFORM public.retry_record_usage(p_user, jsonb_build_array(
    jsonb_build_object(
      'job_id',r.job_id,'kind','resume','model',p_result->>'model','success',v_success,
      'error',left(p_result->>'error',200),'prompt_tokens',coalesce((p_result->>'prompt_tokens')::integer,0),
      'completion_tokens',coalesce((p_result->>'completion_tokens')::integer,0),
      'estimated_cost_cents',coalesce((p_result->>'estimated_cost_cents')::numeric,0)/2,
      'resume_version_id',p_result->>'resume_id','match_score',p_result->>'match_score'
    ),
    jsonb_build_object(
      'job_id',r.job_id,'kind','cover_letter','model',p_result->>'model','success',v_success,
      'error',left(p_result->>'error',200),'prompt_tokens',0,'completion_tokens',0,
      'estimated_cost_cents',coalesce((p_result->>'estimated_cost_cents')::numeric,0)/2,
      'cover_letter_id',p_result->>'cover_id','match_score',p_result->>'match_score'
    )
  ));
  UPDATE public.retry_usage_reservations SET status=CASE WHEN v_success THEN 'succeeded' ELSE 'failed' END,
    result=p_result, completed_at=clock_timestamp() WHERE id=r.id;
  RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.retry_finish_usage(uuid,uuid,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_finish_usage(uuid,uuid,jsonb) TO service_role;

-- Narrow queue creation/re-arm operation. It never resets attempts, history or leases.
CREATE FUNCTION public.retry_enqueue(
  p_user uuid, p_job uuid, p_reason text, p_status text DEFAULT 'queued',
  p_kind text DEFAULT 'packet', p_max_attempts integer DEFAULT 5
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_id uuid;
BEGIN
  PERFORM public.retry_assert_user(p_user);
  IF NOT EXISTS(SELECT 1 FROM public.job_listings WHERE id=p_job AND user_id=p_user) THEN RAISE EXCEPTION 'Job not found'; END IF;
  IF p_kind <> 'packet' OR p_status NOT IN ('queued','quota_limited') OR p_max_attempts NOT BETWEEN 1 AND 5
    OR p_reason IS NULL OR length(trim(p_reason)) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'Invalid retry request'; END IF;
  INSERT INTO public.ai_retry_queue(
    user_id,job_id,kind,status,retry_reason,next_retry_at,max_attempts,history
  ) VALUES(
    p_user,p_job,p_kind,p_status,trim(p_reason),now()+interval '15 minutes',p_max_attempts,
    jsonb_build_array(jsonb_build_object('ts',now(),'event','enqueued','reason',trim(p_reason)))
  )
  ON CONFLICT (user_id,job_id,kind) DO UPDATE SET
    status=EXCLUDED.status,retry_reason=EXCLUDED.retry_reason,
    next_retry_at=EXCLUDED.next_retry_at,retry_status='rearmed'
  WHERE ai_retry_queue.status NOT IN ('completed','retrying','paused','failed','removed')
    AND ai_retry_queue.retry_attempts < ai_retry_queue.max_attempts
    AND ai_retry_queue.lease_token IS NULL
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    SELECT id INTO v_id FROM public.ai_retry_queue WHERE user_id=p_user AND job_id=p_job AND kind=p_kind;
  END IF;
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION public.retry_enqueue(uuid,uuid,text,text,text,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.retry_enqueue(uuid,uuid,text,text,text,integer) TO authenticated,service_role;

-- Owner removal is a tombstone, not deletion: recreation cannot reset attempts or history.
CREATE FUNCTION public.retry_remove(p_user uuid,p_id uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_id uuid;
BEGIN
  PERFORM public.retry_assert_user(p_user);
  UPDATE public.ai_retry_queue SET status='removed',retry_status='removed_by_owner',
    history=history || jsonb_build_array(jsonb_build_object('ts',now(),'event','removed_by_owner'))
  WHERE id=p_id AND user_id=p_user AND status <> 'retrying' AND lease_token IS NULL
    AND status <> 'removed'
  RETURNING id INTO v_id;
  RETURN v_id IS NOT NULL;
END $$;
REVOKE ALL ON FUNCTION public.retry_remove(uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.retry_remove(uuid,uuid) TO authenticated,service_role;

CREATE FUNCTION public.retry_packet_lock(p_user uuid,p_job uuid,p_token uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_count integer;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Trusted server role required' USING ERRCODE = '42501'; END IF;
  PERFORM public.retry_assert_user(p_user);
  IF NOT EXISTS(SELECT 1 FROM public.job_listings WHERE id=p_job AND user_id=p_user) THEN RAISE EXCEPTION 'Job not found'; END IF;
  INSERT INTO public.retry_packet_leases(user_id,job_id,token,expires_at) VALUES(p_user,p_job,p_token,now()+interval '15 minutes') ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count = 1;
END $$;
REVOKE ALL ON FUNCTION public.retry_packet_lock(uuid,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_packet_lock(uuid,uuid,uuid) TO service_role;

CREATE FUNCTION public.retry_packet_unlock(p_user uuid,p_job uuid,p_token uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Trusted server role required' USING ERRCODE = '42501'; END IF;
  PERFORM public.retry_assert_user(p_user);
  DELETE FROM public.retry_packet_leases WHERE user_id=p_user AND job_id=p_job AND token=p_token;
  RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION public.retry_packet_unlock(uuid,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_packet_unlock(uuid,uuid,uuid) TO service_role;

CREATE FUNCTION public.retry_claim(p_user uuid DEFAULT NULL,p_id uuid DEFAULT NULL,p_limit integer DEFAULT 3,p_lease_seconds integer DEFAULT 900) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_rows jsonb;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Trusted server role required' USING ERRCODE = '42501'; END IF;
  IF p_user IS NOT NULL THEN PERFORM public.retry_assert_user(p_user); END IF;
  IF p_limit < 1 OR p_limit > 3 OR p_lease_seconds <> 900 THEN RAISE EXCEPTION 'Invalid claim bounds'; END IF;
  WITH candidates AS (
    SELECT q.id FROM public.ai_retry_queue q JOIN public.retry_controls c ON c.user_id=q.user_id
    WHERE (p_user IS NULL OR q.user_id=p_user) AND (p_id IS NULL OR q.id=p_id)
      AND c.enabled AND NOT c.paused AND q.kind='packet'
      AND q.status IN ('queued','quota_limited') AND q.next_retry_at<=now()
      AND q.retry_attempts<q.max_attempts AND q.lease_token IS NULL
      AND NOT EXISTS(SELECT 1 FROM public.retry_packet_leases l WHERE l.user_id=q.user_id AND l.job_id=q.job_id)
    ORDER BY q.next_retry_at,q.id FOR UPDATE OF q SKIP LOCKED LIMIT p_limit
  ), claimed AS (
    UPDATE public.ai_retry_queue q SET status='retrying',lease_token=gen_random_uuid(),
      lease_expires_at=now()+make_interval(secs=>p_lease_seconds), started_at=now(),last_retry_at=now(),
      retry_attempts=q.retry_attempts+1,retry_status='in_progress',
      history=q.history || jsonb_build_array(jsonb_build_object('ts',now(),'event','claimed','attempt',q.retry_attempts+1))
    FROM candidates c WHERE q.id=c.id RETURNING q.*
  ) SELECT coalesce(jsonb_agg(to_jsonb(claimed)),'[]'::jsonb) INTO v_rows FROM claimed;
  RETURN v_rows;
END $$;
REVOKE ALL ON FUNCTION public.retry_claim(uuid,uuid,integer,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_claim(uuid,uuid,integer,integer) TO service_role;

CREATE FUNCTION public.retry_finish(p_user uuid,p_id uuid,p_token uuid,p_result jsonb) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE r public.ai_retry_queue; v_success boolean:=coalesce((p_result->>'success')::boolean,false); v_status text;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Trusted server role required' USING ERRCODE = '42501'; END IF;
  PERFORM public.retry_assert_user(p_user);
  SELECT * INTO r FROM public.ai_retry_queue WHERE id=p_id AND user_id=p_user FOR UPDATE;
  IF NOT FOUND OR r.status<>'retrying' OR r.lease_token IS DISTINCT FROM p_token OR r.lease_expires_at<=now() THEN RETURN false; END IF;
  IF v_success AND NOT EXISTS (
    SELECT 1 FROM public.applications a
    JOIN public.resume_versions rv ON rv.id=a.resume_version_id AND rv.user_id=a.user_id AND rv.job_id=a.job_id
    JOIN public.cover_letters cl ON cl.id=a.cover_letter_id AND cl.user_id=a.user_id AND cl.job_id=a.job_id
    JOIN public.interview_prep ip ON ip.application_id=a.id AND ip.user_id=a.user_id AND ip.job_id=a.job_id
    WHERE a.user_id=p_user AND a.job_id=r.job_id AND a.status='manual_review'
      AND length(coalesce(rv.summary,''))>0 AND cardinality(rv.bullets)>0 AND length(coalesce(cl.body,''))>0 AND ip.brief<>'{}'::jsonb
  ) THEN RAISE EXCEPTION 'Packet artifacts missing'; END IF;
  v_status := CASE WHEN v_success THEN 'completed' WHEN r.retry_attempts>=r.max_attempts THEN 'failed' ELSE p_result->>'status' END;
  IF v_status NOT IN ('completed','failed','queued','quota_limited','paused') THEN RAISE EXCEPTION 'Invalid result status'; END IF;
  UPDATE public.ai_retry_queue SET status=v_status,retry_status=p_result->>'code',last_error=left(p_result->>'message',400),
    next_retry_at=CASE WHEN v_success THEN next_retry_at ELSE coalesce((p_result->>'next_retry_at')::timestamptz,next_retry_at) END,
    duration_ms=greatest(0,(extract(epoch FROM now()-started_at)*1000)::bigint),
    estimated_cost_cents=coalesce((SELECT sum(estimated_cost_cents) FROM public.openai_usage WHERE user_id=p_user AND job_id=r.job_id AND created_at>=r.started_at),0),
    lease_token=NULL,lease_expires_at=NULL,
    history=history || jsonb_build_array(p_result || jsonb_build_object('ts',now(),'attempt',r.retry_attempts)) WHERE id=p_id;
  IF coalesce((p_result->>'pause')::boolean,false) THEN
    UPDATE public.retry_controls SET paused=true,pause_reason=p_result->>'code',updated_at=now() WHERE user_id=p_user;
  END IF;
  RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.retry_finish(uuid,uuid,uuid,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_finish(uuid,uuid,uuid,jsonb) TO service_role;

CREATE FUNCTION public.retry_recover_leases(p_user uuid DEFAULT NULL) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_count integer;
BEGIN
  IF auth.role() <> 'service_role' THEN RAISE EXCEPTION 'Trusted server role required' USING ERRCODE = '42501'; END IF;
  IF p_user IS NOT NULL THEN PERFORM public.retry_assert_user(p_user); END IF;
  WITH abandoned AS (
    UPDATE public.ai_retry_queue SET status='paused',retry_status='abandoned_lease',last_error='Unknown provider outcome: review required',
      lease_token=NULL,lease_expires_at=NULL,
      history=history || jsonb_build_array(jsonb_build_object('ts',now(),'event','abandoned_lease'))
    WHERE (p_user IS NULL OR user_id=p_user) AND status='retrying' AND lease_expires_at<=now() RETURNING user_id
  ) UPDATE public.retry_controls SET paused=true,pause_reason='abandoned_lease',updated_at=now()
    WHERE user_id IN(SELECT user_id FROM abandoned);
  GET DIAGNOSTICS v_count=ROW_COUNT;
  RETURN v_count;
END $$;
REVOKE ALL ON FUNCTION public.retry_recover_leases(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_recover_leases(uuid) TO service_role;

CREATE FUNCTION public.retry_resume(p_user uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  PERFORM public.retry_assert_user(p_user);
  IF NOT EXISTS(SELECT 1 FROM public.retry_controls WHERE user_id=p_user AND enabled) THEN RETURN false; END IF;
  IF EXISTS(SELECT 1 FROM public.retry_packet_leases WHERE user_id=p_user) THEN RAISE EXCEPTION 'Inspect outstanding packet leases before resuming'; END IF;
  UPDATE public.retry_controls SET paused=false,pause_reason=NULL,updated_at=now() WHERE user_id=p_user AND enabled;
  UPDATE public.ai_retry_queue SET status='queued',next_retry_at=now()
  WHERE user_id=p_user AND status IN('paused','quota_limited') AND retry_attempts<max_attempts AND lease_token IS NULL;
  RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION public.retry_resume(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.retry_resume(uuid) TO authenticated,service_role;
```

## Complete rollback plan

**Not executed. Do not apply without separate authorization. The candidate migration has NOT been applied, so no database rollback is needed now.**

## Safe operational rollback after a future approved activation
1. Set both execution flags to false through the approved deployment process; stop new native scheduled events. This is a future procedure, not authorization.
2. Stop interactive repaired generation; wait for in-flight requests and 900-second queue leases to settle. Do not reset attempts or blindly replay unknown provider outcomes.
3. Export protected audit snapshots of queue rows, controls, usage reservations, packet locks, and usage logs using authorized private storage. Preserve history, counters, and generated artifacts; never put credentials or private exports in public files.
4. Restore the previously approved application artifact and its exact package/lockfile pair through the release system, not ad-hoc Git commands. Keep additive schema and records in place; old source does not require dropping them.
5. Reconcile outstanding packet locks and unknown outcomes manually before any future resume. Do not delete usage reservations to reclaim quota. Do not automatically restore the old HTTP heartbeat: it was unsafe and is currently active in production.
6. Read back queue fingerprints and attempts; verify signed-out protection and owner isolation. Record changes made by in-flight work separately.

## Optional schema withdrawal — only after backup, quiescence and explicit destructive-change approval
Preferred rollback is **retain additive schema**, with flags off. The following complete down SQL is a disposable-environment review script, not an automatically applied migration. Dropping audit tables/columns loses metadata; it must not run against production under current restrictions. No CASCADE; unexpected dependencies must stop the rollback. Existing queue rows, retry_attempts, history, status, and next_retry_at are not updated. There are no replacements of existing functions to restore.

```sql
BEGIN;
DROP FUNCTION public.retry_resume(uuid);
DROP FUNCTION public.retry_recover_leases(uuid);
DROP FUNCTION public.retry_finish(uuid,uuid,uuid,jsonb);
DROP FUNCTION public.retry_claim(uuid,uuid,integer,integer);
DROP FUNCTION public.retry_packet_unlock(uuid,uuid,uuid);
DROP FUNCTION public.retry_packet_lock(uuid,uuid,uuid);
DROP FUNCTION public.retry_finish_usage(uuid,uuid,jsonb);
DROP FUNCTION public.retry_reserve_usage(uuid,uuid);
DROP FUNCTION public.retry_remove(uuid,uuid);
DROP FUNCTION public.retry_enqueue(uuid,uuid,text,text,text,integer);
DROP FUNCTION public.retry_record_usage(uuid,jsonb);
DROP FUNCTION public.retry_assert_user(uuid);
ALTER TABLE public.ai_retry_queue
  DROP COLUMN lease_token,
  DROP COLUMN lease_expires_at,
  DROP COLUMN started_at,
  DROP COLUMN duration_ms,
  DROP COLUMN estimated_cost_cents;
DROP TABLE public.retry_packet_leases;
DROP TABLE public.retry_usage_reservations;
DROP TABLE public.retry_controls;
COMMIT;
```

This optional down script has not been executed or validated as a production rollback. Rollback of partial SQL application should be transaction-level, not guesswork; application tooling manages migration transactions. Active cron registration is a separate resource and is not changed by this SQL. Do not deactivate or restore production schedules without separate approval.


## Stop / approval boundary
**STOPPED at verification/reporting.** No deployment, migration application, generation/provider execution, queue-processing call, attempt reset or scheduler activation occurred in Step 315B. Production configuration was not changed. All 25 records still exist with zero attempts, but existing production heartbeat changed history; unchanged-data confirmation is explicitly withheld. New native scheduler remains unactivated by this work; total production scheduling is not inactive. Resolve security/audit/build/legacy-heartbeat blockers through separately authorized work, not by quietly changing flags, records or schedules.

## Step 315C — Production schedule and queue integrity investigation (read-only, 2026-11-12 13:39 UTC)

### Active schedules
| ID | Name | Frequency | Active | Target | Credentials |
|---|---|---|---|---|---|
| 1 | `ai-retry-queue-heartbeat` | `*/15 * * * *` | yes | published app `/api/public/hooks/retry-queue` (stable production URL) | header token stored in job command — referenced only, not exposed |

- Execution history: 15,607 recorded runs; last run 2026-11-12 13:30:00 UTC, status `succeeded`.
- No other database schedules exist. The Step 315 native Worker cron is **not** in active `wrangler.jsonc` (only in `docs/retry-repair/wrangler.review.jsonc`). External/third-party schedulers could not be inventoried from this workspace.

### Which schedule modified the 25 records
Job 1. The published (pre-Step-315) app still serves the old mutating heartbeat; the 410 retirement exists only in preview source and is not deployed. Observed earlier: 07:00 run appended history to 22 records, 06:30 to two, 06:00 to one.

### Fields changed
- `history` (appended entries; current length 874–880 per record), `updated_at` (latest 2026-11-12 13:00:07 UTC), and heartbeat-driven `next_retry_at`/`retry_status`/`last_retry_at` nudges.
- **Unchanged:** row count 25, `retry_attempts` sum 0, `max_attempts`, `kind`, `job_id`, `user_id`.

### Backups / audit comparison
No point-in-time backup, row-level audit trigger, or pre-change snapshot of `ai_retry_queue` is accessible from this workspace. Comparison is limited to the in-row `history` array and cron run records. History is growing roughly every 15 minutes, so the "unchanged history" requirement is being violated by the live legacy job, not by Step 315 code.

### Security blockers by severity
- **High:** live legacy heartbeat endpoint on production mutates queue rows and is reachable via `/api/public/*`; protection depends solely on a shared header token.
- **High:** unbounded `history` growth (~96 entries/day/record) — storage and readability risk.
- **Medium:** quota/usage evidence rows are user-writable under current RLS, so limit evidence is not tamper-proof until the staged reservation tables are applied.
- **Medium:** staged migration not applied; atomic reservations/fenced claims are not active in production.
- **Low:** `is_admin` security-definer warning (accepted, documented); full-project lint debt.

### Why the production build cannot be independently verified
Workspace rules forbid manually running project builds/typechecks; only automatic preview validation is available (build OK). No isolated deployed environment exists to run a scheduled Worker dry-run, and deploying is prohibited in this step.

### Could new and legacy schedulers run simultaneously?
**Yes, if activated as-is.** Job 1 is independent of the Worker cron. If the review cron were enabled without first disabling job 1 and deploying the 410 endpoint, both would act every 15 minutes: the legacy job would rewrite `next_retry_at`/history while the new processor claims rows, defeating lease fencing assumptions. Required order before activation: (1) deploy retired endpoint, (2) unschedule job 1, (3) apply migration, (4) enable flags + cron.

### Restrictions honored
No schedules modified, no queue writes, no attempts reset, no retries executed, no deploy, no migrations, no automation activated.

## Step 315D — Remediation readiness and safe cutover plan (planned only, 2026-11-12 13:40 UTC)

**Assessment: NO-GO.** Checklist: `docs/retry-repair/cutover-checklist.md`. Nothing was executed.

### Job 1 pause mechanism
- `cron.alter_job(1, active := false)` (reversible), later `cron.unschedule(1)`. Requires the privileged data-change path; the sandbox read role is denied on schema `cron` (verified). Verification queries in checklist §2/§5.

### Old endpoint
- **Deployed (production):** pre-315 handler; job 1's runs report `succeeded` and queue `history`/`updated_at` advance every 15 min — it mutates rows.
- **Staged:** `src/routes/api/public/hooks/retry-queue.ts` returns 410 with no reads/writes/provider calls. Retirement takes effect only on publish. Pausing job 1 *before* publish is required because unpublished code changes nothing in production.

### Staged migration review
- Dependencies: only `public.ai_retry_queue`, `auth.uid()`, `gen_random_uuid()`; no extensions beyond defaults.
- Permissions: every `retry_*` function `REVOKE ALL FROM PUBLIC`, EXECUTE to authenticated/service_role only, `SECURITY DEFINER` with fixed `search_path`; owner assertion via `retry_assert_user`.
- RLS: new tables have owner-read only; no user INSERT/UPDATE/DELETE grants.
- Claiming: `FOR UPDATE SKIP LOCKED`, due/max/paused gating, lease tokens; 11 disposable-DB tests passed earlier (concurrent claims, fencing, recovery).
- Reservations: row-locked daily count ≤ 25; concurrent test passed.
- Rollback compatibility: purely additive (new tables, nullable columns, one NOT NULL DEFAULT 0); legacy code ignores them. Note: the first claim increments `retry_attempts` and appends history — so the migration is safe to apply but the 25 records stay untouched only while the scheduler and Retry buttons remain disabled.

### Deployment order
1 Backup+fingerprint → 2 pause job 1 → 3 verify 60 min no writes → 4 publish (410 endpoint, flags off) → 5 apply migration with security fixes → 6 regenerate types → 7 24h observation → 8 unschedule job 1 → (separate approval) scheduler.

### Remaining security issues
- **S1 High — user-editable AI usage records:** `openai_usage` has owner INSERT/UPDATE/DELETE policies (roles `public`). A user can delete/alter usage rows and defeat legacy count-based limits. Fix: revoke user write grants; write only via server/security-definer path; keep SELECT.
- **S2 High — user-editable queue rows:** `ai_retry_queue` allows owner UPDATE/DELETE, so a client could clear `lease_token`, reset attempts or rewrite history, undermining fencing and the preservation requirement. Fix: drop user UPDATE/INSERT policies; mutations only via `retry_*` RPCs. Keep DELETE only if "Remove" is required, else route through RPC.
- **S3 High — live mutating public endpoint** (until §2+§3 done).
- **M1** unbounded history growth (~96 entries/record/day while job 1 runs).
- **M2** `retry_assert_user` callable by authenticated users (harmless check, but expose minimal surface).
- **L1** accepted `is_admin` definer warning; legacy lint debt.

### Production build verification plan
Manual builds are disallowed in this workspace, so evidence will be: (a) latest automatic preview build OK; (b) publish-time build log captured from the platform; (c) post-publish smoke: endpoint 410, public pages load, auth redirect works, flags off. A Worker `scheduled()` dry-run cannot be verified without an isolated deployed environment — remains a prerequisite for scheduler activation, not for this cutover.

### Rollback
Never re-enable job 1 or restore the mutating endpoint. App rollback only to builds containing the 410 handler. DB rollback leaves additive objects inert; destructive withdrawal requires backup + explicit approval.

### GO/NO-GO per action
| Action | Status | Prerequisites |
|---|---|---|
| Backup/fingerprint | GO (read-only) | owner approval to export |
| Pause job 1 | NO-GO | backup done; owner approval; privileged path |
| Publish 410 endpoint | NO-GO | job 1 paused + 60 min clean; publish build log |
| Apply migration | NO-GO | S1/S2 fixes added and re-tested on disposable DB |
| Unschedule job 1 | NO-GO | 24h clean observation |
| Activate scheduler | NO-GO | separate approval; isolated scheduled dry-run |

### Restrictions honored
No production SQL writes, schedule changes, deploys, migrations, retries, or queue changes.
