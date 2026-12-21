UPDATE pandora_memory_native.always_on_embedder_jobs
SET status = 'failed',
    last_error = 'Supabase Edge Function CPUTime exceeded on oversized batch; superseded by verified single-item dispatch.',
    completed_at = now()
WHERE status = 'running'
  AND created_at < now() - interval '30 seconds';

SELECT cron.alter_job(
  job_id := 4,
  schedule := '5 seconds',
  command := 'SELECT pandora_memory_native.always_on_trigger_embedder_v1(1);',
  active := true
);
