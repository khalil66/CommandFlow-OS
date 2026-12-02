"""Step 315E authorization tests. Run only against disposable /tmp/retry-pg:55439."""
import importlib.util
import json
from pathlib import Path
import unittest
import uuid

spec = importlib.util.spec_from_file_location(
    "retry_fixture_helpers", str(Path(__file__).with_name("retry-database.test.py"))
)
h = importlib.util.module_from_spec(spec)
spec.loader.exec_module(h)


class RetrySecurityTests(unittest.TestCase):
    def test_usage_forge_edit_delete_and_cross_user_read_are_denied(self):
        user, job = h.owner()
        h.sql(
            f"INSERT INTO openai_usage(user_id,kind,success) "
            f"SELECT '{user}','resume',true FROM generate_series(1,25);"
        )
        statements = [
            f"INSERT INTO openai_usage(user_id,kind,success) VALUES('{user}','resume',true)",
            f"UPDATE openai_usage SET success=false WHERE user_id='{user}'",
            f"DELETE FROM openai_usage WHERE user_id='{user}'",
        ]
        for statement in statements:
            result = h.sql(
                f"SET ROLE authenticated; {statement};",
                user=user,
                role="authenticated",
                success=False,
            )
            self.assertNotEqual(result.returncode, 0, statement)
        self.assertEqual(
            h.value(
                h.sql(
                    f"SET ROLE authenticated; SELECT count(*) FROM openai_usage WHERE user_id='{user}';",
                    user=user,
                    role="authenticated",
                )
            ),
            "25",
        )
        other = str(uuid.uuid4())
        self.assertEqual(
            h.value(
                h.sql(
                    f"SET ROLE authenticated; SELECT count(*) FROM openai_usage WHERE user_id='{user}';",
                    user=other,
                    role="authenticated",
                )
            ),
            "0",
        )
        self.assertNotEqual(
            h.sql(
                f"SET ROLE authenticated; SELECT retry_reserve_usage('{user}','{job}');",
                user=user,
                role="authenticated",
                success=False,
            ).returncode,
            0,
        )

    def test_queue_attempt_history_lease_insert_delete_tampering_is_denied(self):
        user, job = h.owner()
        queue_id = h.queue(
            user,
            job,
            retry_attempts=2,
            history='[{"event":"original"}]',
        )
        statements = [
            f"UPDATE ai_retry_queue SET retry_attempts=0,history='[]',lease_token=NULL WHERE id='{queue_id}'",
            f"INSERT INTO ai_retry_queue(user_id,job_id,kind) VALUES('{user}','{job}','forged')",
            f"DELETE FROM ai_retry_queue WHERE id='{queue_id}'",
        ]
        for statement in statements:
            result = h.sql(
                f"SET ROLE authenticated; {statement};",
                user=user,
                role="authenticated",
                success=False,
            )
            self.assertNotEqual(result.returncode, 0, statement)
        self.assertEqual(
            h.value(h.sql(f"SELECT retry_attempts FROM ai_retry_queue WHERE id='{queue_id}';")),
            "2",
        )
        self.assertEqual(
            h.value(h.sql(f"SELECT history->0->>'event' FROM ai_retry_queue WHERE id='{queue_id}';")),
            "original",
        )
        other = str(uuid.uuid4())
        self.assertEqual(
            h.value(
                h.sql(
                    f"SET ROLE authenticated; SELECT count(*) FROM ai_retry_queue WHERE id='{queue_id}';",
                    user=other,
                    role="authenticated",
                )
            ),
            "0",
        )

    def test_cross_user_rpc_calls_are_denied(self):
        user, job = h.owner()
        other, _ = h.owner()
        queue_id = h.queue(user, job)
        calls = [
            f"SELECT retry_enqueue('{user}','{job}','cross-user')",
            f"SELECT retry_remove('{user}','{queue_id}')",
            f"SELECT retry_reserve_usage('{user}','{job}')",
            f"SELECT retry_resume('{user}')",
        ]
        for call in calls:
            result = h.sql(
                f"SET ROLE authenticated; {call};",
                user=other,
                role="authenticated",
                success=False,
            )
            self.assertNotEqual(result.returncode, 0, call)

    def test_authenticated_and_anonymous_cannot_execute_trusted_result_rpcs(self):
        user, job = h.owner()
        reservation = h.value(h.sql(f"SELECT retry_reserve_usage('{user}','{job}');"))
        queue_id = h.queue(user, job)
        token = str(uuid.uuid4())
        calls = [
            f"SELECT retry_assert_user('{user}')",
            f"SELECT retry_record_usage('{user}','[{{\"kind\":\"resume\",\"success\":true}}]')",
            f"SELECT retry_finish_usage('{user}','{reservation}','{{\"success\":true}}')",
            f"SELECT retry_packet_lock('{user}','{job}','{token}')",
            f"SELECT retry_packet_unlock('{user}','{job}','{token}')",
            f"SELECT retry_claim('{user}',NULL,1,900)",
            f"SELECT retry_finish('{user}','{queue_id}','{token}','{{\"success\":false,\"status\":\"queued\"}}')",
            f"SELECT retry_recover_leases('{user}')",
        ]
        for role in ("authenticated", "anon"):
            for call in calls:
                result = h.sql(
                    f"SET ROLE {role}; {call};",
                    user=user if role == "authenticated" else None,
                    role=role,
                    success=False,
                )
                self.assertNotEqual(result.returncode, 0, f"{role}: {call}")
        self.assertEqual(
            h.value(h.sql(f"SELECT count(*) FROM openai_usage WHERE user_id='{user}';")),
            "0",
        )

    def test_trusted_usage_logging_and_owner_readback(self):
        user, job = h.owner()
        rows = json.dumps([
            {"kind": "resume", "success": True, "job_id": job, "model": "fake", "estimated_cost_cents": 1},
            {"kind": "cover_letter", "success": True, "job_id": job, "model": "fake", "estimated_cost_cents": 1},
        ])
        self.assertEqual(
            h.value(h.sql(f"SELECT retry_record_usage('{user}','{rows}'::jsonb);")),
            "2",
        )
        self.assertEqual(
            h.value(
                h.sql(
                    f"SET ROLE authenticated; SELECT count(*) FROM openai_usage WHERE user_id='{user}' AND success;",
                    user=user,
                    role="authenticated",
                )
            ),
            "2",
        )
        other, _ = h.owner()
        foreign = json.dumps([{"kind": "resume", "success": True, "job_id": job}])
        self.assertNotEqual(
            h.sql(f"SELECT retry_record_usage('{other}','{foreign}'::jsonb);", success=False).returncode,
            0,
        )

    def test_authorized_enqueue_rearm_and_remove_preserve_counters(self):
        user, job = h.owner()
        enqueue = (
            f"SET ROLE authenticated; SELECT retry_enqueue('{user}','{job}','initial','queued','packet',5);"
        )
        queue_id = h.value(h.sql(enqueue, user=user, role="authenticated"))
        original_history = h.value(h.sql(f"SELECT history::text FROM ai_retry_queue WHERE id='{queue_id}';"))
        rearm = (
            f"SET ROLE authenticated; SELECT retry_enqueue('{user}','{job}','rearmed','quota_limited','packet',5);"
        )
        self.assertEqual(h.value(h.sql(rearm, user=user, role="authenticated")), queue_id)
        self.assertEqual(h.value(h.sql(f"SELECT retry_attempts FROM ai_retry_queue WHERE id='{queue_id}';")), "0")
        self.assertEqual(h.value(h.sql(f"SELECT history::text FROM ai_retry_queue WHERE id='{queue_id}';")), original_history)
        h.sql(f"UPDATE ai_retry_queue SET next_retry_at=now() WHERE id='{queue_id}';")
        claimed = h.claim(user)[0]
        self.assertEqual(
            h.value(
                h.sql(
                    f"SET ROLE authenticated; SELECT retry_remove('{user}','{queue_id}');",
                    user=user,
                    role="authenticated",
                )
            ),
            "f",
        )
        self.assertEqual(h.value(h.sql(f"SELECT retry_attempts FROM ai_retry_queue WHERE id='{queue_id}';")), "1")
        h.sql(f"UPDATE ai_retry_queue SET status='queued',lease_token=NULL,lease_expires_at=NULL WHERE id='{queue_id}';")
        self.assertEqual(
            h.value(
                h.sql(
                    f"SET ROLE authenticated; SELECT retry_remove('{user}','{queue_id}');",
                    user=user,
                    role="authenticated",
                )
            ),
            "t",
        )
        self.assertEqual(h.value(h.sql(f"SELECT status FROM ai_retry_queue WHERE id='{queue_id}';")), "removed")
        self.assertEqual(h.value(h.sql(rearm, user=user, role="authenticated")), queue_id)
        self.assertEqual(h.value(h.sql(f"SELECT status FROM ai_retry_queue WHERE id='{queue_id}';")), "removed")
        self.assertEqual(h.value(h.sql(f"SELECT retry_attempts FROM ai_retry_queue WHERE id='{queue_id}';")), "1")
        self.assertEqual(h.value(h.sql(f"SELECT history->0->>'event' FROM ai_retry_queue WHERE id='{queue_id}';")), "enqueued")
        self.assertEqual(h.claim(user), [])
        self.assertEqual(claimed["retry_attempts"], 1)

    def test_legitimate_server_reservation_finish_and_queue_failure_path(self):
        user, job = h.owner()
        reservation = h.value(h.sql(f"SELECT retry_reserve_usage('{user}','{job}');"))
        result = json.dumps({"success": True, "model": "fake", "prompt_tokens": 10, "completion_tokens": 5})
        self.assertEqual(
            h.value(h.sql(f"SELECT retry_finish_usage('{user}','{reservation}','{result}');")),
            "t",
        )
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM openai_usage WHERE user_id='{user}' AND success;")), "2")
        queue_id = h.queue(user, job)
        claimed = h.claim(user)[0]
        failure = json.dumps({"success": False, "status": "queued", "code": "temporary", "next_retry_at": "2099-01-01T00:00:00Z"})
        self.assertEqual(
            h.value(h.sql(f"SELECT retry_finish('{user}','{queue_id}','{claimed['lease_token']}','{failure}');")),
            "t",
        )
        self.assertEqual(h.value(h.sql(f"SELECT status FROM ai_retry_queue WHERE id='{queue_id}';")), "queued")
        self.assertEqual(h.value(h.sql(f"SELECT retry_attempts FROM ai_retry_queue WHERE id='{queue_id}';")), "1")

    def test_all_twenty_five_preexisting_records_are_preserved(self):
        user = "00000000-0000-4000-8000-000000000315"
        self.assertEqual(h.value(h.sql(f"SELECT count(*) FROM ai_retry_queue WHERE user_id='{user}';")), "25")
        self.assertEqual(h.value(h.sql(f"SELECT sum(retry_attempts) FROM ai_retry_queue WHERE user_id='{user}';")), "0")
        self.assertEqual(
            h.value(
                h.sql(
                    f"SELECT bool_and(history='[{{\"event\":\"preexisting\"}}]'::jsonb "
                    f"AND status='quota_limited' AND retry_reason='preservation-fixture' "
                    f"AND updated_at='2026-01-01T00:00:00Z' AND lease_token IS NULL "
                    f"AND estimated_cost_cents=0) FROM ai_retry_queue WHERE user_id='{user}';"
                )
            ),
            "t",
        )
        self.assertEqual(h.value(h.sql(
            "SELECT count(*)=25 AND bool_and("
            "to_jsonb(q)-ARRAY['lease_token','lease_expires_at','started_at','duration_ms','estimated_cost_cents']"
            "=s.original) FROM retry_preservation_snapshot s JOIN ai_retry_queue q USING(id);"
        )), "t")

    def test_rpc_catalog_and_table_privileges_are_least_privilege(self):
        self.assertEqual(h.value(h.sql(
            "SELECT count(*)=12 AND bool_and(prosecdef AND "
            "proconfig @> ARRAY['search_path=public, pg_temp'] "
            "AND NOT has_function_privilege('anon',p.oid,'EXECUTE') "
            "AND has_function_privilege('service_role',p.oid,'EXECUTE')) "
            "FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace "
            "WHERE n.nspname='public' AND proname LIKE 'retry_%';"
        )), "t")
        for table in ('openai_usage','ai_retry_queue'):
            self.assertEqual(h.value(h.sql(
                f"SELECT has_table_privilege('authenticated','{table}','SELECT') "
                f"AND NOT has_table_privilege('authenticated','{table}','INSERT,UPDATE,DELETE') "
                f"AND NOT has_table_privilege('anon','{table}','SELECT,INSERT,UPDATE,DELETE');"
            )), "t")

    def test_missing_identity_and_anonymous_owner_rpcs_are_denied(self):
        user, job = h.owner()
        queue_id = h.queue(user, job)
        calls = [
            f"SELECT retry_enqueue('{user}','{job}','unauthorized')",
            f"SELECT retry_remove('{user}','{queue_id}')",
            f"SELECT retry_reserve_usage('{user}','{job}')",
            f"SELECT retry_resume('{user}')",
        ]
        for role in ('anon','authenticated'):
            for call in calls:
                self.assertNotEqual(h.sql(
                    f"SET ROLE {role}; {call};",role=role,success=False
                ).returncode,0,call)


if __name__ == "__main__":
    unittest.main(verbosity=2)
