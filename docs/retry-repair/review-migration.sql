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
