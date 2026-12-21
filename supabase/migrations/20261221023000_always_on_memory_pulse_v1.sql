-- Always-On Memory Pulse RPC + safe fallback for unregistered project keys
-- Applied and verified on Tokyo Supabase xyefkykwuppbweabvvmk on 2026-12-21
CREATE OR REPLACE FUNCTION pandora_memory_native.always_on_enqueue_event_v1(
  p_project_key text,
  p_source_system text,
  p_event_type text,
  p_idempotency_key text,
  p_payload jsonb DEFAULT '{}'::jsonb,
  p_source_ref text DEFAULT NULL,
  p_actor_identity text DEFAULT 'system',
  p_namespace text DEFAULT 'real_life'
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pandora_memory_native
AS $$
DECLARE
  v_project_id uuid;
  v_resolved_project_key text := p_project_key;
  v_event_id uuid;
  v_queue_id uuid;
  v_payload jsonb := COALESCE(p_payload, '{}'::jsonb);
  v_payload_text text := COALESCE(p_payload::text, '{}');
  v_dedup boolean := false;
BEGIN
  IF v_payload_text ~* '(gh[pousr]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{16,}|sbp_[A-Za-z0-9]{20,}|sb_secret_[A-Za-z0-9_-]{16,}|sk-[A-Za-z0-9_-]{20,}|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY)' THEN
    RAISE EXCEPTION 'ALWAYS_ON_SECRET_REJECTED' USING ERRCODE = '22023';
  END IF;

  SELECT id INTO v_project_id
  FROM pandora_memory_native.pandora_projects
  WHERE project_key = p_project_key AND memory_namespace = p_namespace
  LIMIT 1;

  IF v_project_id IS NULL THEN
    SELECT id INTO v_project_id
    FROM pandora_memory_native.pandora_projects
    WHERE project_key = 'mcpmaster-pandoras-box' AND memory_namespace = 'real_life'
    LIMIT 1;
    v_resolved_project_key := 'mcpmaster-pandoras-box';
    IF p_project_key IS NOT NULL AND p_project_key <> '' THEN
      v_payload := v_payload || jsonb_build_object('requested_project_key', p_project_key);
    END IF;
  END IF;

  IF v_project_id IS NULL THEN
    RAISE EXCEPTION 'ALWAYS_ON_UNKNOWN_PROJECT' USING ERRCODE = '22023';
  END IF;

  INSERT INTO pandora_memory_native.always_on_event_inbox (
    project_id, namespace, source_system, source_ref, event_type,
    actor_identity, idempotency_key, payload, processing_state
  ) VALUES (
    v_project_id, p_namespace, p_source_system, p_source_ref, p_event_type,
    p_actor_identity, p_idempotency_key, v_payload, 'queued'
  )
  ON CONFLICT (idempotency_key) DO NOTHING
  RETURNING id INTO v_event_id;

  IF v_event_id IS NULL THEN
    v_dedup := true;
    SELECT id INTO v_event_id
    FROM pandora_memory_native.always_on_event_inbox
    WHERE idempotency_key = p_idempotency_key;
  END IF;

  INSERT INTO pandora_memory_native.always_on_work_queue (
    queue_class, project_id, event_id, idempotency_key, status, payload
  ) VALUES (
    'memory_ingest', v_project_id, v_event_id, 'ingest:' || p_idempotency_key, 'queued',
    jsonb_build_object('event_type', p_event_type, 'source_system', p_source_system)
  )
  ON CONFLICT (idempotency_key) DO NOTHING
  RETURNING id INTO v_queue_id;

  IF v_queue_id IS NULL THEN
    SELECT id INTO v_queue_id
    FROM pandora_memory_native.always_on_work_queue
    WHERE idempotency_key = 'ingest:' || p_idempotency_key;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'event_id', v_event_id,
    'queue_id', v_queue_id,
    'resolved_project_key', v_resolved_project_key,
    'deduplicated', v_dedup
  );
END;
$$;

CREATE OR REPLACE FUNCTION pandora_memory_native.always_on_pulse_v1(
  p_project_key text DEFAULT NULL,
  p_namespace text DEFAULT 'real_life',
  p_findings_limit integer DEFAULT 15,
  p_inbox_limit integer DEFAULT 10
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pandora_memory_native
AS $$
DECLARE
  v_findings_limit integer := GREATEST(1, LEAST(COALESCE(p_findings_limit, 15), 50));
  v_inbox_limit integer := GREATEST(1, LEAST(COALESCE(p_inbox_limit, 10), 50));
  v_project_filter text := NULLIF(trim(COALESCE(p_project_key, '')), '');
  v_heartbeat jsonb;
  v_cron_jobs jsonb;
  v_open_incidents jsonb;
  v_open_findings jsonb;
  v_recent_events jsonb;
BEGIN
  SELECT to_jsonb(h) INTO v_heartbeat
  FROM (
    SELECT
      checked_at,
      overall_status,
      queue_depth,
      oldest_unprocessed_age_seconds,
      retry_count,
      dead_letter_count,
      open_incidents_count,
      open_findings_count,
      pending_review_count,
      canonical_item_count,
      last_scholar_run_at
    FROM pandora_memory_native.always_on_guardian_heartbeats
    ORDER BY checked_at DESC
    LIMIT 1
  ) h;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'jobname', j.jobname,
    'schedule', j.schedule,
    'active', j.active,
    'last_status', r.status,
    'last_run_at', r.start_time
  ) ORDER BY j.jobname), '[]'::jsonb)
  INTO v_cron_jobs
  FROM cron.job j
  LEFT JOIN LATERAL (
    SELECT status, start_time
    FROM cron.job_run_details d
    WHERE d.jobid = j.jobid
    ORDER BY d.start_time DESC
    LIMIT 1
  ) r ON true
  WHERE j.jobname LIKE 'pandora-memory-always-on-%';

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'incident_key', incident_key,
    'severity', severity,
    'category', category,
    'title', title,
    'detail', detail,
    'opened_at', opened_at,
    'last_seen_at', last_seen_at
  ) ORDER BY last_seen_at DESC), '[]'::jsonb)
  INTO v_open_incidents
  FROM pandora_memory_native.always_on_guardian_incidents
  WHERE status = 'open';

  SELECT COALESCE(jsonb_agg(f ORDER BY f.last_detected_at DESC), '[]'::jsonb)
  INTO v_open_findings
  FROM (
    SELECT
      id,
      finding_kind,
      subject_key,
      namespace,
      title,
      detail,
      confidence,
      status,
      first_detected_at,
      last_detected_at
    FROM pandora_memory_native.always_on_working_intelligence
    WHERE status = 'open'
      AND namespace = p_namespace
      AND (v_project_filter IS NULL OR subject_key = v_project_filter)
    ORDER BY last_detected_at DESC
    LIMIT v_findings_limit
  ) f;

  SELECT COALESCE(jsonb_agg(e ORDER BY e.ingested_at DESC), '[]'::jsonb)
  INTO v_recent_events
  FROM (
    SELECT
      i.id,
      COALESCE(p.project_key, 'unscoped') AS project_key,
      i.namespace,
      i.source_system,
      i.event_type,
      i.source_ref,
      i.processing_state,
      i.ingested_at,
      i.processed_at
    FROM pandora_memory_native.always_on_event_inbox i
    LEFT JOIN pandora_memory_native.pandora_projects p ON p.id = i.project_id
    WHERE i.namespace = p_namespace
      AND (v_project_filter IS NULL OR p.project_key = v_project_filter)
    ORDER BY i.ingested_at DESC
    LIMIT v_inbox_limit
  ) e;

  RETURN jsonb_build_object(
    'ok', true,
    'schema_version', 'memory.always-on-pulse.v1',
    'checked_at', now(),
    'namespace', p_namespace,
    'project_filter', v_project_filter,
    'overall_status', COALESCE(v_heartbeat->>'overall_status', 'unknown'),
    'latest_heartbeat', v_heartbeat,
    'cron_jobs', v_cron_jobs,
    'open_incidents', v_open_incidents,
    'open_findings', v_open_findings,
    'recent_events', v_recent_events
  );
END;
$$;

REVOKE ALL ON FUNCTION pandora_memory_native.always_on_pulse_v1(text, text, integer, integer)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION pandora_memory_native.always_on_pulse_v1(text, text, integer, integer)
TO supabase_read_only_user;
