CREATE ROLE anon;
CREATE ROLE authenticated;
CREATE ROLE service_role BYPASSRLS;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql AS $$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql AS $$ SELECT coalesce(nullif(current_setting('request.jwt.claim.role',true),''),'anon') $$;
GRANT USAGE ON SCHEMA auth TO anon,authenticated,service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA auth TO anon,authenticated,service_role;
CREATE TABLE public.job_listings(id uuid PRIMARY KEY,user_id uuid NOT NULL);
CREATE TABLE public.resume_versions(id uuid PRIMARY KEY,user_id uuid,job_id uuid,summary text,bullets text[]);
CREATE TABLE public.cover_letters(id uuid PRIMARY KEY,user_id uuid,job_id uuid,body text);
CREATE TABLE public.applications(id uuid PRIMARY KEY,user_id uuid,job_id uuid,status text,resume_version_id uuid,cover_letter_id uuid);
CREATE TABLE public.interview_prep(id uuid PRIMARY KEY,user_id uuid,job_id uuid,application_id uuid,brief jsonb);
CREATE TABLE public.openai_usage(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),user_id uuid,job_id uuid,kind text,model text,success boolean,error text,prompt_tokens integer,completion_tokens integer,estimated_cost_cents numeric,resume_version_id uuid,cover_letter_id uuid,match_score integer,created_at timestamptz DEFAULT now());
CREATE TABLE public.ai_retry_queue(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),user_id uuid NOT NULL,job_id uuid NOT NULL,
  kind text NOT NULL DEFAULT 'packet',status text NOT NULL DEFAULT 'queued',
  retry_attempts integer NOT NULL DEFAULT 0,max_attempts integer NOT NULL DEFAULT 5,
  next_retry_at timestamptz NOT NULL DEFAULT now(),last_retry_at timestamptz,
  retry_reason text,retry_status text,last_error text,history jsonb NOT NULL DEFAULT '[]'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id,job_id,kind)
);
CREATE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.updated_at=now(); RETURN NEW; END $$;
CREATE TRIGGER update_ai_retry_queue_updated_at BEFORE UPDATE ON public.ai_retry_queue FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();
GRANT ALL ON TABLE public.job_listings,public.resume_versions,public.cover_letters,public.applications,public.interview_prep TO service_role;
GRANT ALL ON TABLE public.openai_usage,public.ai_retry_queue TO anon,authenticated,service_role;
GRANT UPDATE(success),INSERT(user_id,kind,success) ON public.openai_usage TO authenticated;
GRANT UPDATE(retry_attempts,history) ON public.ai_retry_queue TO authenticated;
ALTER TABLE public.openai_usage ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ai_retry_queue ENABLE ROW LEVEL SECURITY;
CREATE POLICY "own select openai_usage" ON public.openai_usage FOR SELECT TO PUBLIC USING(auth.uid()=user_id);
CREATE POLICY "own insert openai_usage" ON public.openai_usage FOR INSERT TO PUBLIC WITH CHECK(auth.uid()=user_id);
CREATE POLICY "own update openai_usage" ON public.openai_usage FOR UPDATE TO PUBLIC USING(auth.uid()=user_id);
CREATE POLICY "own delete openai_usage" ON public.openai_usage FOR DELETE TO PUBLIC USING(auth.uid()=user_id);
CREATE POLICY "own select ai_retry_queue" ON public.ai_retry_queue FOR SELECT TO PUBLIC USING(auth.uid()=user_id);
CREATE POLICY "own insert ai_retry_queue" ON public.ai_retry_queue FOR INSERT TO PUBLIC WITH CHECK(auth.uid()=user_id);
CREATE POLICY "own update ai_retry_queue" ON public.ai_retry_queue FOR UPDATE TO PUBLIC USING(auth.uid()=user_id);
CREATE POLICY "own delete ai_retry_queue" ON public.ai_retry_queue FOR DELETE TO PUBLIC USING(auth.uid()=user_id);

-- Twenty-five fake pre-migration rows prove the candidate preserves existing records.
INSERT INTO public.job_listings
SELECT md5('315e-job-'||g)::uuid,'00000000-0000-4000-8000-000000000315'::uuid FROM generate_series(1,25) g;
INSERT INTO public.ai_retry_queue(id,user_id,job_id,kind,status,retry_attempts,max_attempts,next_retry_at,retry_reason,history,created_at,updated_at)
SELECT md5('315e-queue-'||g)::uuid,'00000000-0000-4000-8000-000000000315'::uuid,
  md5('315e-job-'||g)::uuid,'packet','quota_limited',0,5,'2099-01-01T00:00:00Z',
  'preservation-fixture',jsonb_build_array(jsonb_build_object('event','preexisting')),
  '2026-01-01T00:00:00Z','2026-01-01T00:00:00Z'
FROM generate_series(1,25) g;
CREATE TABLE public.retry_preservation_snapshot AS
SELECT id,to_jsonb(q) AS original FROM public.ai_retry_queue q;
