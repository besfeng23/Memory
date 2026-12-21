SELECT cron.alter_job(
  job_id := 4,
  schedule := '* * * * *',
  command := 'SELECT pandora_memory_native.always_on_trigger_embedder_v1(1);',
  active := true
);
