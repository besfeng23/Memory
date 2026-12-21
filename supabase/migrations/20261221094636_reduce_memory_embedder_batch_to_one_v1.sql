CREATE OR REPLACE FUNCTION pandora_memory_native.always_on_trigger_embedder_v1(p_batch_size integer DEFAULT 1)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'pandora_memory_native', 'extensions', 'net'
AS $function$
DECLARE
  v_remaining integer;
  v_batch integer := GREATEST(1, LEAST(COALESCE(p_batch_size, 1), 1));
  v_token text;
  v_token_hash text;
  v_job_id uuid;
  v_req_id bigint;
BEGIN
  SELECT count(*)::integer INTO v_remaining
  FROM pandora_memory_native.memory_items m
  LEFT JOIN pandora_memory_native.memory_item_embeddings e
    ON e.memory_item_id = m.id
  WHERE m.is_active = true
    AND m.revoked_at IS NULL
    AND m.superseded_by IS NULL
    AND m.canon_status IN ('hard_canon', 'soft_canon')
    AND (
      e.memory_item_id IS NULL
      OR e.content_hash IS DISTINCT FROM COALESCE(
        m.content_hash,
        encode(
          extensions.digest(
            convert_to(COALESCE(m.title, '') || E'\\n' || COALESCE(m.body, ''), 'UTF8'),
            'sha256'
          ),
          'hex'
        )
      )
    );

  IF v_remaining = 0 THEN
    RETURN jsonb_build_object('ok', true, 'skipped', true, 'remaining', 0);
  END IF;

  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  v_token_hash := encode(extensions.digest(convert_to(v_token, 'UTF8'), 'sha256'), 'hex');

  INSERT INTO pandora_memory_native.always_on_embedder_jobs (token_hash, batch_size, remaining_count)
  VALUES (v_token_hash, v_batch, v_remaining)
  RETURNING id INTO v_job_id;

  SELECT net.http_post(
    url := 'https://xyefkykwuppbweabvvmk.supabase.co/functions/v1/pandora-memory-embedder',
    headers := jsonb_build_object(
      'content-type', 'application/json',
      'x-embedder-token', v_token
    ),
    body := jsonb_build_object(
      'job_id', v_job_id,
      'batch_size', v_batch
    ),
    timeout_milliseconds := 55000
  ) INTO v_req_id;

  DELETE FROM pandora_memory_native.always_on_embedder_jobs
  WHERE created_at < now() - interval '7 days';

  RETURN jsonb_build_object(
    'ok', true,
    'skipped', false,
    'job_id', v_job_id,
    'request_id', v_req_id,
    'remaining', v_remaining
  );
END;
$function$;

SELECT cron.alter_job(
  job_id := 4,
  schedule := '10 seconds',
  command := 'SELECT pandora_memory_native.always_on_trigger_embedder_v1(1);',
  active := true
);
