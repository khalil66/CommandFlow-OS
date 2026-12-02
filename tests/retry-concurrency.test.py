"""Step 315F adversarial tests; only the disposable fixture database is used."""
import concurrent.futures
import importlib.util
import json
from pathlib import Path
import subprocess
import time
import unittest
import uuid

spec = importlib.util.spec_from_file_location(
    "retry_fixture_helpers", str(Path(__file__).with_name("retry-database.test.py"))
)
h = importlib.util.module_from_spec(spec)
spec.loader.exec_module(h)


def parallel(fn, count=64):
    with concurrent.futures.ThreadPoolExecutor(max_workers=24) as pool:
        return list(pool.map(fn, range(count)))


def reserve(user, job):
    return h.value(h.sql(f"SELECT retry_reserve_usage('{user}','{job}');"))


def reserve_attempt(user, job):
    return h.sql(
        f"SET ROLE authenticated; SELECT retry_reserve_usage('{user}','{job}');",
        user=user, role="authenticated", success=False,
    ).returncode == 0


def finish(user, reservation, success=True, **extra):
    result = json.dumps({"success": success, "model": "fake", **extra})
    return h.sql(
        f"SET ROLE service_role; SELECT retry_finish_usage('{user}','{reservation}','{result}');",
        success=False,
    )


def used(user, count, kind="resume"):
    h.sql(f"INSERT INTO openai_usage(user_id,kind,success) SELECT '{user}','{kind}',true FROM generate_series(1,{count});")


class AdversarialConcurrencyTests(unittest.TestCase):
    def test_remove_reenqueue_race_keeps_identity_attempts_and_history(self):
        user, job = h.owner()
        q = h.queue(user, job, retry_attempts=4, max_attempts=4, history='[{"event":"original"}]')
        def operation(i):
            call = f"retry_remove('{user}','{q}')" if i % 2 else f"retry_enqueue('{user}','{job}','recreate','queued','packet',5)"
            return h.sql(f"SET ROLE authenticated; SELECT {call};", user=user, role="authenticated")
        parallel(operation)
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM ai_retry_queue WHERE user_id='{user}' AND job_id='{job}';")), "1")
        self.assertEqual(h.value(h.sql(f"SELECT id='{q}' AND retry_attempts=4 AND max_attempts=4 AND status='removed' AND jsonb_array_length(history)=2 AND history->0->>'event'='original' FROM ai_retry_queue WHERE id='{q}';")), "t")
        self.assertEqual(h.claim(user), [])

    def test_exhausted_reenqueue_cannot_increase_original_limit(self):
        user, job = h.owner()
        q = h.queue(user, job, retry_attempts=2, max_attempts=2, history='[{"event":"exhausted"}]')
        before = h.value(h.sql(f"SELECT to_jsonb(q)::text FROM ai_retry_queue q WHERE id='{q}';"))
        results = parallel(lambda _: h.value(h.sql(f"SET ROLE authenticated; SELECT retry_enqueue('{user}','{job}','new budget','queued','packet',5);", user=user, role="authenticated")))
        self.assertEqual(set(results), {q})
        self.assertEqual(h.value(h.sql(f"SELECT to_jsonb(q)::text FROM ai_retry_queue q WHERE id='{q}';")), before)
        self.assertEqual(h.claim(user), [])

    def test_fifth_attempt_failure_remove_recreate_cannot_claim_sixth(self):
        user, job = h.owner()
        q = h.queue(user, job, retry_attempts=4)
        claimed = h.claim(user)[0]
        payload = json.dumps({"success": False, "status": "queued", "code": "fake_failure"})
        h.sql(f"SELECT retry_finish('{user}','{q}','{claimed['lease_token']}','{payload}'); SELECT retry_remove('{user}','{q}'); SELECT retry_enqueue('{user}','{job}','again');")
        self.assertEqual(h.value(h.sql(f"SELECT retry_attempts=5 AND status='removed' AND jsonb_array_length(history)=3 FROM ai_retry_queue WHERE id='{q}';")), "t")
        self.assertEqual(h.claim(user), [])

    def test_remove_claim_race_never_revokes_active_lease(self):
        user, job = h.owner()
        q = h.queue(user, job, history='[{"event":"original"}]')
        def operation(i):
            return h.sql(f"SELECT retry_remove('{user}','{q}');") if i % 2 else h.claim(user)
        parallel(operation, 24)
        self.assertEqual(h.value(h.sql(f"SELECT (status='removed' AND retry_attempts=0 AND lease_token IS NULL) OR (status='retrying' AND retry_attempts=1 AND lease_token IS NOT NULL) FROM ai_retry_queue WHERE id='{q}';")), "t")
        self.assertEqual(h.value(h.sql(f"SELECT history->0->>'event' FROM ai_retry_queue WHERE id='{q}';")), "original")

    def test_24_of_25_resume_limit_accepts_exactly_one_concurrently(self):
        user, job = h.owner()
        used(user, 24)
        self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 1)

    def test_25_of_25_cover_limit_accepts_zero_concurrently(self):
        user, job = h.owner()
        used(user, 25, "cover_letter")
        self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 0)

    def test_24_pending_plus_finalization_accepts_only_one(self):
        user, job = h.owner()
        ids = [reserve(user, job) for _ in range(24)]
        def operation(i):
            if i < 24:
                self.assertEqual(finish(user, ids[i]).returncode, 0)
                return False
            return reserve_attempt(user, job)
        self.assertEqual(sum(parallel(operation, 88)), 1)
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM retry_usage_reservations WHERE user_id='{user}';")), "25")

    def test_concurrent_duplicate_finalization_logs_once_no_double_refund(self):
        user, job = h.owner()
        r = reserve(user, job)
        self.assertTrue(all(result.returncode == 0 for result in parallel(lambda _: finish(user, r, estimated_cost_cents=2))))
        self.assertEqual(h.value(h.sql(f"SELECT count(*)=2 AND sum(estimated_cost_cents)=2 FROM openai_usage WHERE user_id='{user}';")), "t")
        self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 24)

    def test_conflicting_finalization_cannot_rewrite_result(self):
        user, job = h.owner()
        r = reserve(user, job)
        self.assertEqual(finish(user, r).returncode, 0)
        self.assertNotEqual(finish(user, r, success=False).returncode, 0)
        self.assertEqual(h.value(h.sql(f"SELECT status='succeeded' AND result->>'success'='true' FROM retry_usage_reservations WHERE id='{r}';")), "t")

    def test_old_pending_reservations_still_count_today(self):
        user, job = h.owner()
        for _ in range(25):
            reserve(user, job)
        h.sql(f"UPDATE retry_usage_reservations SET usage_day=current_date-2,created_at=now()-interval '2 days' WHERE user_id='{user}';")
        self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 0)

    def test_old_failed_unknown_outcomes_do_not_refund_capacity(self):
        user, job = h.owner()
        for _ in range(25):
            r = reserve(user, job)
            self.assertEqual(finish(user, r, success=False).returncode, 0)
        h.sql(f"UPDATE retry_usage_reservations SET usage_day=current_date-2,created_at=now()-interval '2 days',completed_at=now()-interval '2 days' WHERE user_id='{user}';")
        self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 0)

    def test_expired_queue_and_packet_leases_never_release_usage(self):
        user, job = h.owner()
        for _ in range(25):
            reserve(user, job)
        q = h.queue(user, job)
        h.claim(user)
        token = str(uuid.uuid4())
        h.sql(f"SELECT retry_packet_lock('{user}','{job}','{token}'); UPDATE retry_packet_leases SET expires_at=now()-interval '2 days' WHERE user_id='{user}'; UPDATE ai_retry_queue SET lease_expires_at=now()-interval '2 days' WHERE id='{q}'; UPDATE retry_usage_reservations SET usage_day=current_date-2,created_at=now()-interval '2 days' WHERE user_id='{user}'; SELECT retry_recover_leases('{user}');")
        self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 0)
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM retry_packet_leases WHERE user_id='{user}';")), "1")
        self.assertEqual(h.claim(user), [])

    def test_late_previous_day_finish_and_new_requests_keep_25_cap(self):
        user, job = h.owner()
        r = reserve(user, job)
        h.sql(f"UPDATE retry_usage_reservations SET usage_day=current_date-1,created_at=now()-interval '1 day' WHERE id='{r}';")
        used(user, 24)
        def operation(i):
            if i == 0:
                self.assertEqual(finish(user, r).returncode, 0)
                return False
            return reserve_attempt(user, job)
        self.assertEqual(sum(parallel(operation)), 0)
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM openai_usage WHERE user_id='{user}' AND kind='resume' AND success;")), "25")

    def test_logging_failure_rolls_back_evidence_and_retains_full_capacity(self):
        user, job = h.owner()
        ids = [reserve(user, job) for _ in range(25)]
        trigger = "fake_fail_" + uuid.uuid4().hex
        h.sql(f"CREATE FUNCTION {trigger}() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF NEW.user_id='{user}'::uuid AND NEW.kind='cover_letter' THEN RAISE EXCEPTION 'simulated second-row logging failure'; END IF; RETURN NEW; END $$; CREATE TRIGGER {trigger} BEFORE INSERT ON openai_usage FOR EACH ROW EXECUTE FUNCTION {trigger}();")
        try:
            self.assertNotEqual(finish(user, ids[0]).returncode, 0)
            self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM openai_usage WHERE user_id='{user}';")), "0")
            self.assertEqual(h.value(h.sql(f"SELECT status FROM retry_usage_reservations WHERE id='{ids[0]}';")), "reserved")
            self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 0)
        finally:
            h.sql(f"DROP TRIGGER {trigger} ON openai_usage; DROP FUNCTION {trigger}();")
        self.assertEqual(finish(user, ids[0]).returncode, 0)
        self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 0)

    def test_duplicate_failure_and_negative_cost_cannot_refund(self):
        user, job = h.owner()
        ids = [reserve(user, job) for _ in range(25)]
        self.assertTrue(all(result.returncode == 0 for result in parallel(lambda _: finish(user, ids[0], success=False))))
        self.assertNotEqual(finish(user, ids[1], estimated_cost_cents=-1).returncode, 0)
        self.assertEqual(h.value(h.sql(f"SELECT count(*)=2 AND min(estimated_cost_cents)>=0 FROM openai_usage WHERE user_id='{user}';")), "t")
        self.assertEqual(h.value(h.sql(f"SELECT status FROM retry_usage_reservations WHERE id='{ids[1]}';")), "reserved")
        self.assertEqual(sum(parallel(lambda _: reserve_attempt(user, job))), 0)

    def test_owner_quotas_are_independent_under_contention(self):
        first, job1 = h.owner()
        second, job2 = h.owner()
        used(first, 24)
        used(second, 24)
        results = parallel(lambda i: (i % 2, reserve_attempt(first if i % 2 else second, job1 if i % 2 else job2)))
        self.assertEqual(sum(ok for owner, ok in results if owner == 1), 1)
        self.assertEqual(sum(ok for owner, ok in results if owner == 0), 1)

    def test_reservation_status_day_result_and_deletion_are_client_protected(self):
        user, job = h.owner()
        r = reserve(user, job)
        for statement in (
            f"UPDATE retry_usage_reservations SET status='succeeded',usage_day=current_date-1,result='{{}}' WHERE id='{r}'",
            f"DELETE FROM retry_usage_reservations WHERE id='{r}'",
            f"INSERT INTO retry_usage_reservations(user_id,status) VALUES('{user}','succeeded')",
        ):
            self.assertNotEqual(h.sql(f"SET ROLE authenticated; {statement};", user=user, role="authenticated", success=False).returncode, 0)
        other, _ = h.owner()
        self.assertEqual(h.value(h.sql(f"SET ROLE authenticated; SELECT count(*) FROM retry_usage_reservations WHERE id='{r}';", user=other, role="authenticated")), "0")

    def test_expired_or_refunded_reservation_status_is_not_supported(self):
        user, job = h.owner()
        r = reserve(user, job)
        for status in ("expired", "refunded", "cancelled"):
            self.assertNotEqual(h.sql(f"UPDATE retry_usage_reservations SET status='{status}' WHERE id='{r}';", success=False).returncode, 0)
        self.assertEqual(h.value(h.sql(f"SELECT status FROM retry_usage_reservations WHERE id='{r}';")), "reserved")

    def test_malformed_finalization_never_releases_reservation(self):
        user, job = h.owner()
        r = reserve(user, job)
        for payload in ("null", "{}", '{"success":"true"}', "[]"):
            self.assertNotEqual(h.sql(f"SELECT retry_finish_usage('{user}','{r}','{payload}');", success=False).returncode, 0)
        self.assertEqual(h.value(h.sql(f"SELECT status FROM retry_usage_reservations WHERE id='{r}';")), "reserved")
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM openai_usage WHERE user_id='{user}';")), "0")

    def test_reserve_append_and_old_day_finish_share_owner_wide_lock(self):
        user, job = h.owner()
        r = reserve(user, job)
        h.sql(f"UPDATE retry_usage_reservations SET usage_day=current_date-1 WHERE id='{r}';")
        name = "315f-lock-" + uuid.uuid4().hex
        blocker = subprocess.Popen(h.BASE + ["-c", f"SET application_name='{name}'; BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('{user}:usage',0)); SELECT pg_sleep(4); COMMIT;"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            for _ in range(100):
                if h.value(h.sql(f"SELECT count(*) FROM pg_stat_activity WHERE application_name='{name}' AND wait_event='PgSleep';")) == "1":
                    break
                time.sleep(.01)
            else:
                self.fail("Lock holder never became ready")
            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
                calls = [
                    pool.submit(reserve_attempt, user, job),
                    pool.submit(finish, user, r),
                    pool.submit(h.sql, f"SELECT retry_record_usage('{user}','[{{\"kind\":\"interview_prep\",\"success\":false}}]');"),
                ]
                for _ in range(100):
                    if h.value(h.sql("SELECT count(*) FROM pg_stat_activity WHERE wait_event='advisory';")) == "3":
                        break
                    time.sleep(.01)
                else:
                    self.fail("All three paths must wait on the same owner-wide lock")
                self.assertTrue(all(not call.done() for call in calls))
                self.assertTrue(calls[0].result())
                self.assertEqual(calls[1].result().returncode, 0)
                self.assertEqual(calls[2].result().returncode, 0)
        finally:
            blocker.wait()
            if blocker.stderr:
                blocker.stderr.close()

    def test_stale_snapshot_isolation_fails_closed_for_all_usage_paths(self):
        user, job = h.owner()
        r = reserve(user, job)
        calls = (
            f"SELECT retry_reserve_usage('{user}','{job}')",
            f"SELECT retry_finish_usage('{user}','{r}','{{\"success\":true}}')",
            f"SELECT retry_record_usage('{user}','[{{\"kind\":\"resume\",\"success\":true}}]')",
        )
        for isolation in ("REPEATABLE READ", "SERIALIZABLE"):
            for call in calls:
                result = h.sql(f"BEGIN ISOLATION LEVEL {isolation}; {call}; COMMIT;", success=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("requires READ COMMITTED", result.stderr)
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM retry_usage_reservations WHERE user_id='{user}';")), "1")
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM openai_usage WHERE user_id='{user}';")), "0")


if __name__ == "__main__":
    unittest.main(verbosity=2)