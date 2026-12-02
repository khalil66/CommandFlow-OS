# Step 315F review-only rollback plan

**Not executed. Do not apply without separate authorization. The candidate migration has NOT been applied, so no database rollback is needed now.**

## Safe operational rollback after a future approved activation
1. Set both execution flags to false through the approved deployment process; stop new native scheduled events. This is a future procedure, not authorization.
2. Stop interactive repaired generation; wait for in-flight requests and 900-second queue leases to settle. Do not reset attempts or blindly replay unknown provider outcomes.
3. Export protected audit snapshots of queue rows, controls, usage reservations, packet locks, and usage logs using authorized private storage. Preserve history, counters, and generated artifacts; never put credentials or private exports in public files.
4. Restore only an approved artifact containing the non-mutating 410 endpoint and hardened RPC logging/queue compatibility. Keep hardened grants, owner-read policies, RPCs and audit records. A legacy artifact requiring direct usage/queue writes is NOT compatible; fail closed rather than restoring unsafe privileges.
5. Reconcile outstanding packet locks and unknown outcomes manually before any future resume. Do not delete usage reservations to reclaim quota. Do not automatically restore the old HTTP heartbeat: it was unsafe and is currently active in production.
   All reserved/failed holds now count across dates. Retain owner-wide locking, READ COMMITTED guards and immutable finalization; no TTL, expiry/refund, evidence deletion or decrementing counter is a supported recovery action. A lost logging acknowledgement is not proof of failure.
6. Read back queue fingerprints and attempts; verify signed-out protection and owner isolation. Record changes made by in-flight work separately.

## Optional schema withdrawal — only after backup, quiescence and explicit destructive-change approval
Preferred rollback is **retain additive schema**, with flags off. The following complete down SQL is a disposable-environment review script, not an automatically applied migration. Dropping audit tables/columns loses metadata; it must not run against production under current restrictions. No CASCADE; unexpected dependencies must stop the rollback. Existing queue rows, retry_attempts, history, status, and next_retry_at are not updated. The authorization changes are intentionally retained: never re-grant user writes or restore owner-write policies. Schema withdrawal makes the hardened app unavailable if it needs the removed RPCs, so it is not a production compatibility rollback.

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

Step 315F parsed and executed this optional down script only against the isolated PostgreSQL fixture, replacing COMMIT with ROLLBACK (exit 0); all 12 functions and all 25 original fixture rows remained afterward. It has not been executed or validated as a production rollback. Rollback of partial SQL application should be transaction-level, not guesswork; application tooling manages migration transactions. Active cron registration is a separate resource and is not changed by this SQL. Do not deactivate or restore production schedules without separate approval.
