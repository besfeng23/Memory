-- Always-On Pandora Memory v1 (Event Inbox, Durable Queue, Scholar, Guardian, pg_cron)
-- Applied and verified on Tokyo Supabase xyefkykwuppbweabvvmk on 2026-12-21
CREATE EXTENSION IF NOT EXISTS pg_cron;

CREATE TABLE IF NOT EXISTS pandora_memory_native.always_on_event_inbox (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  project_id uuid REFERENCES pandora_memory_native.pandora_projects(id) ON DELETE RESTRICT,
  namespace text NOT NULL DEFAULT 'real_life' CHECK (namespace IN ('real_life', 'au')),
  source_system text NOT NULL,
  source_ref text,
  event_type text NOT NULL,
  actor_identity text NOT NULL DEFAULT 'system',
  observed_at timestamptz NOT NULL DEFAULT now(),
  ingested_at timestamptz NOT NULL DEFAULT now(),
  source_hash text,
  sensitivity_class text NOT NULL DEFAULT 'operational' CHECK (sensitivity_class IN ('operational', 'internal', 'restricted')),
  idempotency_key text NOT NULL UNIQUE,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  processing_state text NOT NULL DEFAULT 'pending' CHECK (processing_state IN ('pending', 'queued', 'processed', 'failed', 'dead_letter')),
  processed_at timestamptz,
  last_error text
);

CREATE INDEX IF NOT EXISTS always_on_event_inbox_state_ingested_idx
  ON pandora_memory_native.always_on_event_inbox (processing_state, ingested_at ASC);
CREATE INDEX IF NOT EXISTS always_on_event_inbox_project_idx
  ON pandora_memory_native.always_on_event_inbox (project_id, ingested_at DESC);

CREATE TABLE IF NOT EXISTS pandora_memory_native.always_on_work_queue (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  queue_class text NOT NULL CHECK (queue_class IN (
    'memory_ingest', 'memory_extract', 'memory_verify', 'memory_reconcile',
    'memory_embed', 'memory_consolidate', 'memory_retry', 'memory_dead_letter'
  )),
  project_id uuid REFERENCES pandora_memory_native.pandora_projects(id) ON DELETE RESTRICT,
  event_id uuid REFERENCES pandora_memory_native.always_on_event_inbox(id) ON DELETE CASCADE,
  idempotency_key text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'claimed', 'completed', 'retry_scheduled', 'dead_letter')),
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  max_attempts integer NOT NULL DEFAULT 5 CHECK (max_attempts BETWEEN 1 AND 20),
  next_run_at timestamptz NOT NULL DEFAULT now(),
  locked_until timestamptz,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz
);

CREATE INDEX IF NOT EXISTS always_on_work_queue_ready_idx
  ON pandora_memory_native.always_on_work_queue (status, next_run_at ASC);

CREATE TABLE IF NOT EXISTS pandora_memory_native.always_on_working_intelligence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  project_id uuid REFERENCES pandora_memory_native.pandora_projects(id) ON DELETE RESTRICT,
  namespace text NOT NULL DEFAULT 'real_life' CHECK (namespace IN ('real_life', 'au')),
  finding_kind text NOT NULL CHECK (finding_kind IN (
    'stale_canon', 'duplicate_candidate', 'contradiction_candidate',
    'pending_review_backlog', 'inactive_project', 'next_action_candidate'
  )),
  subject_key text NOT NULL,
  fingerprint text NOT NULL UNIQUE,
  title text NOT NULL,
  detail text NOT NULL,
  confidence numeric(4,3) NOT NULL DEFAULT 0.800 CHECK (confidence >= 0 AND confidence <= 1),
  source_record_ids uuid[] NOT NULL DEFAULT '{}'::uuid[],
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'acknowledged', 'resolved', 'dismissed')),
  first_detected_at timestamptz NOT NULL DEFAULT now(),
  last_detected_at timestamptz NOT NULL DEFAULT now(),
  resolved_at timestamptz
);

CREATE INDEX IF NOT EXISTS always_on_working_intelligence_status_idx
  ON pandora_memory_native.always_on_working_intelligence (status, finding_kind, last_detected_at DESC);

CREATE TABLE IF NOT EXISTS pandora_memory_native.always_on_guardian_incidents (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  incident_key text NOT NULL UNIQUE,
  severity text NOT NULL CHECK (severity IN ('warning', 'critical')),
  category text NOT NULL,
  title text NOT NULL,
  detail text NOT NULL,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved')),
  opened_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  resolved_at timestamptz,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE TABLE IF NOT EXISTS pandora_memory_native.always_on_guardian_heartbeats (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  checked_at timestamptz NOT NULL DEFAULT now(),
  overall_status text NOT NULL CHECK (overall_status IN ('healthy', 'degraded', 'critical')),
  queue_depth integer NOT NULL DEFAULT 0,
  oldest_unprocessed_age_seconds integer NOT NULL DEFAULT 0,
  retry_count integer NOT NULL DEFAULT 0,
  dead_letter_count integer NOT NULL DEFAULT 0,
  open_incidents_count integer NOT NULL DEFAULT 0,
  open_findings_count integer NOT NULL DEFAULT 0,
  pending_review_count integer NOT NULL DEFAULT 0,
  canonical_item_count integer NOT NULL DEFAULT 0,
  last_scholar_run_at timestamptz,
  details jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS always_on_guardian_heartbeats_checked_idx
  ON pandora_memory_native.always_on_guardian_heartbeats (checked_at DESC);

ALTER TABLE pandora_memory_native.always_on_event_inbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_event_inbox FORCE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_work_queue ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_work_queue FORCE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_working_intelligence ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_working_intelligence FORCE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_guardian_incidents ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_guardian_incidents FORCE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_guardian_heartbeats ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_guardian_heartbeats FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  pandora_memory_native.always_on_event_inbox,
  pandora_memory_native.always_on_work_queue,
  pandora_memory_native.always_on_working_intelligence,
  pandora_memory_native.always_on_guardian_incidents,
  pandora_memory_native.always_on_guardian_heartbeats
FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE
  pandora_memory_native.always_on_working_intelligence,
  pandora_memory_native.always_on_guardian_incidents,
  pandora_memory_native.always_on_guardian_heartbeats
TO pandora_memory_runtime;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'pandora_memory_native' AND tablename = 'always_on_working_intelligence' AND policyname = 'runtime_select') THEN
    CREATE POLICY runtime_select ON pandora_memory_native.always_on_working_intelligence FOR SELECT TO pandora_memory_runtime USING (true);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'pandora_memory_native' AND tablename = 'always_on_guardian_incidents' AND policyname = 'runtime_select') THEN
    CREATE POLICY runtime_select ON pandora_memory_native.always_on_guardian_incidents FOR SELECT TO pandora_memory_runtime USING (true);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'pandora_memory_native' AND tablename = 'always_on_guardian_heartbeats' AND policyname = 'runtime_select') THEN
    CREATE POLICY runtime_select ON pandora_memory_native.always_on_guardian_heartbeats FOR SELECT TO pandora_memory_runtime USING (true);
  END IF;
END $$;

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
  v_event_id uuid;
  v_queue_id uuid;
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
    RAISE EXCEPTION 'ALWAYS_ON_UNKNOWN_PROJECT' USING ERRCODE = '22023';
  END IF;

  INSERT INTO pandora_memory_native.always_on_event_inbox (
    project_id, namespace, source_system, source_ref, event_type,
    actor_identity, idempotency_key, payload, processing_state
  ) VALUES (
    v_project_id, p_namespace, p_source_system, p_source_ref, p_event_type,
    p_actor_identity, p_idempotency_key, COALESCE(p_payload, '{}'::jsonb), 'queued'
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
    'deduplicated', v_dedup
  );
END;
$$;

CREATE OR REPLACE FUNCTION pandora_memory_native.always_on_drain_queue_v1(
  p_batch_size integer DEFAULT 25
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pandora_memory_native
AS $$
DECLARE
  v_job record;
  v_processed integer := 0;
  v_failed integer := 0;
  v_dead_lettered integer := 0;
  v_limit integer := GREATEST(1, LEAST(COALESCE(p_batch_size, 25), 100));
BEGIN
  UPDATE pandora_memory_native.always_on_work_queue
  SET status = CASE WHEN attempts >= max_attempts THEN 'dead_letter' ELSE 'retry_scheduled' END,
      queue_class = CASE WHEN attempts >= max_attempts THEN 'memory_dead_letter' ELSE 'memory_retry' END,
      locked_until = NULL,
      last_error = COALESCE(last_error, 'worker_lock_expired'),
      updated_at = now()
  WHERE status = 'claimed' AND locked_until < now();

  FOR v_job IN
    SELECT *
    FROM pandora_memory_native.always_on_work_queue
    WHERE status IN ('queued', 'retry_scheduled')
      AND next_run_at <= now()
    ORDER BY next_run_at ASC
    LIMIT v_limit
    FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      UPDATE pandora_memory_native.always_on_work_queue
      SET status = 'claimed',
          attempts = attempts + 1,
          locked_until = now() + interval '2 minutes',
          updated_at = now()
      WHERE id = v_job.id;

      IF v_job.event_id IS NOT NULL THEN
        UPDATE pandora_memory_native.always_on_event_inbox
        SET processing_state = 'processed',
            processed_at = now(),
            last_error = NULL
        WHERE id = v_job.event_id;
      END IF;

      UPDATE pandora_memory_native.always_on_work_queue
      SET status = 'completed',
          locked_until = NULL,
          completed_at = now(),
          last_error = NULL,
          updated_at = now()
      WHERE id = v_job.id;

      v_processed := v_processed + 1;
    EXCEPTION WHEN OTHERS THEN
      IF (v_job.attempts + 1) >= v_job.max_attempts THEN
        UPDATE pandora_memory_native.always_on_work_queue
        SET status = 'dead_letter',
            queue_class = 'memory_dead_letter',
            locked_until = NULL,
            last_error = left(SQLERRM, 500),
            updated_at = now()
        WHERE id = v_job.id;

        IF v_job.event_id IS NOT NULL THEN
          UPDATE pandora_memory_native.always_on_event_inbox
          SET processing_state = 'dead_letter',
              last_error = left(SQLERRM, 500)
          WHERE id = v_job.event_id;
        END IF;
        v_dead_lettered := v_dead_lettered + 1;
      ELSE
        UPDATE pandora_memory_native.always_on_work_queue
        SET status = 'retry_scheduled',
            queue_class = 'memory_retry',
            locked_until = NULL,
            next_run_at = now() + make_interval(mins => LEAST(60, (2 ^ LEAST(v_job.attempts, 5))::integer)),
            last_error = left(SQLERRM, 500),
            updated_at = now()
        WHERE id = v_job.id;
        v_failed := v_failed + 1;
      END IF;
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'ok', true,
    'processed', v_processed,
    'retried', v_failed,
    'dead_lettered', v_dead_lettered,
    'ran_at', now()
  );
END;
$$;

CREATE OR REPLACE FUNCTION pandora_memory_native.always_on_scholar_pass_v1()
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pandora_memory_native
AS $$
DECLARE
  v_run_at timestamptz := now();
  v_seen_fingerprints text[] := '{}'::text[];
  v_rec record;
  v_fp text;
  v_upserted integer := 0;
  v_resolved integer := 0;
BEGIN
  FOR v_rec IN
    SELECT
      p.id AS project_id,
      c.namespace,
      COALESCE(p.project_key, 'unscoped') AS project_key,
      count(*)::integer AS pending_count,
      min(q.created_at) AS oldest_created_at,
      array_agg(q.id ORDER BY q.created_at ASC) AS review_ids
    FROM pandora_memory_native.memory_review_queue_items q
    JOIN pandora_memory_native.memory_capture_candidates c
      ON c.source_ref = q.source_ref AND c.namespace = q.namespace
    LEFT JOIN pandora_memory_native.pandora_projects p
      ON p.id = c.project_id
    WHERE q.status = 'pending_review'
      AND q.created_at < v_run_at - interval '24 hours'
    GROUP BY p.id, c.namespace, COALESCE(p.project_key, 'unscoped')
  LOOP
    v_fp := 'pending_review_backlog:' || v_rec.project_key || ':' || v_rec.namespace;
    v_seen_fingerprints := array_append(v_seen_fingerprints, v_fp);

    INSERT INTO pandora_memory_native.always_on_working_intelligence (
      project_id, namespace, finding_kind, subject_key, fingerprint,
      title, detail, confidence, source_record_ids, status, first_detected_at, last_detected_at, resolved_at
    ) VALUES (
      v_rec.project_id,
      v_rec.namespace,
      'pending_review_backlog',
      v_rec.project_key,
      v_fp,
      format('%s pending Memory items waiting over 24h in %s', v_rec.pending_count, v_rec.project_key),
      format('Oldest unreviewed item dates from %s. Review and approve or reject explicitly; Scholar never auto-promotes.', to_char(v_rec.oldest_created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"')),
      0.950,
      v_rec.review_ids[1:20],
      'open',
      v_run_at,
      v_run_at,
      NULL
    )
    ON CONFLICT (fingerprint) DO UPDATE SET
      title = EXCLUDED.title,
      detail = EXCLUDED.detail,
      source_record_ids = EXCLUDED.source_record_ids,
      status = CASE WHEN pandora_memory_native.always_on_working_intelligence.status = 'dismissed' THEN 'dismissed' ELSE 'open' END,
      last_detected_at = v_run_at,
      resolved_at = NULL;

    v_upserted := v_upserted + 1;
  END LOOP;

  FOR v_rec IN
    SELECT
      m.id,
      p.id AS project_id,
      m.namespace::text AS namespace,
      COALESCE(p.project_key, 'unscoped') AS project_key,
      m.title,
      m.review_due_at
    FROM pandora_memory_native.memory_items m
    LEFT JOIN pandora_memory_native.pandora_projects p ON p.id = m.project_id
    WHERE m.is_active = true
      AND m.revoked_at IS NULL
      AND m.superseded_by IS NULL
      AND m.canon_status IN ('hard_canon', 'soft_canon')
      AND m.review_due_at IS NOT NULL
      AND m.review_due_at < v_run_at
    LIMIT 50
  LOOP
    v_fp := 'stale_canon:' || v_rec.id::text;
    v_seen_fingerprints := array_append(v_seen_fingerprints, v_fp);

    INSERT INTO pandora_memory_native.always_on_working_intelligence (
      project_id, namespace, finding_kind, subject_key, fingerprint,
      title, detail, confidence, source_record_ids, status, first_detected_at, last_detected_at, resolved_at
    ) VALUES (
      v_rec.project_id,
      v_rec.namespace,
      'stale_canon',
      v_rec.project_key,
      v_fp,
      'Canonical record past review due date: ' || left(v_rec.title, 120),
      format('Review was due at %s. Verify current reality and submit a correction candidate if outdated.', to_char(v_rec.review_due_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"')),
      0.900,
      ARRAY[v_rec.id],
      'open',
      v_run_at,
      v_run_at,
      NULL
    )
    ON CONFLICT (fingerprint) DO UPDATE SET
      last_detected_at = v_run_at,
      status = CASE WHEN pandora_memory_native.always_on_working_intelligence.status = 'dismissed' THEN 'dismissed' ELSE 'open' END,
      resolved_at = NULL;

    v_upserted := v_upserted + 1;
  END LOOP;

  FOR v_rec IN
    SELECT
      p.id AS project_id,
      m.namespace::text AS namespace,
      COALESCE(p.project_key, 'unscoped') AS project_key,
      lower(trim(m.title)) AS norm_title,
      count(*)::integer AS dup_count,
      array_agg(m.id ORDER BY m.created_at DESC) AS item_ids
    FROM pandora_memory_native.memory_items m
    LEFT JOIN pandora_memory_native.pandora_projects p ON p.id = m.project_id
    WHERE m.is_active = true
      AND m.revoked_at IS NULL
      AND m.superseded_by IS NULL
      AND m.canon_status IN ('hard_canon', 'soft_canon')
    GROUP BY p.id, m.namespace::text, COALESCE(p.project_key, 'unscoped'), lower(trim(m.title))
    HAVING count(*) > 1
    LIMIT 50
  LOOP
    v_fp := 'duplicate_canon:' || v_rec.project_key || ':' || encode(extensions.digest(convert_to(v_rec.norm_title, 'UTF8'), 'sha256'), 'hex');
    v_seen_fingerprints := array_append(v_seen_fingerprints, v_fp);

    INSERT INTO pandora_memory_native.always_on_working_intelligence (
      project_id, namespace, finding_kind, subject_key, fingerprint,
      title, detail, confidence, source_record_ids, status, first_detected_at, last_detected_at, resolved_at
    ) VALUES (
      v_rec.project_id,
      v_rec.namespace,
      'duplicate_candidate',
      v_rec.project_key,
      v_fp,
      format('Duplicate canonical records (%s copies): %s', v_rec.dup_count, left(v_rec.norm_title, 100)),
      'Multiple active canonical items share the same project and title. Consolidate by superseding older copies through governed review.',
      0.850,
      v_rec.item_ids[1:10],
      'open',
      v_run_at,
      v_run_at,
      NULL
    )
    ON CONFLICT (fingerprint) DO UPDATE SET
      title = EXCLUDED.title,
      source_record_ids = EXCLUDED.source_record_ids,
      last_detected_at = v_run_at,
      status = CASE WHEN pandora_memory_native.always_on_working_intelligence.status = 'dismissed' THEN 'dismissed' ELSE 'open' END,
      resolved_at = NULL;

    v_upserted := v_upserted + 1;
  END LOOP;

  UPDATE pandora_memory_native.always_on_working_intelligence
  SET status = 'resolved',
      resolved_at = v_run_at
  WHERE status = 'open'
    AND finding_kind IN ('pending_review_backlog', 'stale_canon', 'duplicate_candidate')
    AND NOT (fingerprint = ANY(v_seen_fingerprints));
  GET DIAGNOSTICS v_resolved = ROW_COUNT;

  INSERT INTO pandora_memory_native.always_on_event_inbox (
    project_id, namespace, source_system, source_ref, event_type,
    actor_identity, observed_at, idempotency_key, payload, processing_state, processed_at
  )
  SELECT
    p.id, 'real_life', 'memory_scholar', 'always_on_scholar_pass_v1', 'memory.scholar.completed',
    'pg_cron', v_run_at, 'scholar:' || to_char(v_run_at AT TIME ZONE 'UTC', 'YYYYMMDDHH24MISS'),
    jsonb_build_object('findings_active', v_upserted, 'findings_resolved', v_resolved),
    'processed', v_run_at
  FROM pandora_memory_native.pandora_projects p
  WHERE p.project_key = 'memory' AND p.memory_namespace = 'real_life'
  LIMIT 1
  ON CONFLICT (idempotency_key) DO NOTHING;

  RETURN jsonb_build_object(
    'ok', true,
    'findings_active', v_upserted,
    'findings_resolved', v_resolved,
    'ran_at', v_run_at
  );
END;
$$;

CREATE OR REPLACE FUNCTION pandora_memory_native.always_on_guardian_check_v1()
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pandora_memory_native
AS $$
DECLARE
  v_now timestamptz := now();
  v_queue_depth integer;
  v_oldest_age integer;
  v_retry_count integer;
  v_dead_letter_count integer;
  v_open_findings integer;
  v_pending_reviews integer;
  v_canonical_count integer;
  v_last_scholar timestamptz;
  v_open_incidents integer;
  v_status text := 'healthy';
BEGIN
  SELECT count(*)::integer INTO v_queue_depth
  FROM pandora_memory_native.always_on_work_queue
  WHERE status IN ('queued', 'claimed', 'retry_scheduled');

  SELECT COALESCE(EXTRACT(EPOCH FROM (v_now - min(ingested_at)))::integer, 0) INTO v_oldest_age
  FROM pandora_memory_native.always_on_event_inbox
  WHERE processing_state IN ('pending', 'queued');

  SELECT count(*)::integer INTO v_retry_count
  FROM pandora_memory_native.always_on_work_queue
  WHERE status = 'retry_scheduled';

  SELECT count(*)::integer INTO v_dead_letter_count
  FROM pandora_memory_native.always_on_work_queue
  WHERE status = 'dead_letter';

  SELECT count(*)::integer INTO v_open_findings
  FROM pandora_memory_native.always_on_working_intelligence
  WHERE status = 'open';

  SELECT count(*)::integer INTO v_pending_reviews
  FROM pandora_memory_native.memory_review_queue_items
  WHERE status = 'pending_review';

  SELECT count(*)::integer INTO v_canonical_count
  FROM pandora_memory_native.memory_items
  WHERE is_active = true AND revoked_at IS NULL AND superseded_by IS NULL AND canon_status IN ('hard_canon', 'soft_canon');

  SELECT max(processed_at) INTO v_last_scholar
  FROM pandora_memory_native.always_on_event_inbox
  WHERE event_type = 'memory.scholar.completed';

  IF v_dead_letter_count > 0 THEN
    INSERT INTO pandora_memory_native.always_on_guardian_incidents (
      incident_key, severity, category, title, detail, status, opened_at, last_seen_at, resolved_at, metadata
    ) VALUES (
      'queue:dead_letter_present', 'critical', 'queue',
      format('%s dead-letter Memory work item(s) need attention', v_dead_letter_count),
      'One or more queued Memory jobs exhausted retries and moved to memory_dead_letter.',
      'open', v_now, v_now, NULL, jsonb_build_object('dead_letter_count', v_dead_letter_count)
    )
    ON CONFLICT (incident_key) DO UPDATE SET
      detail = EXCLUDED.detail, status = 'open', last_seen_at = v_now, resolved_at = NULL, metadata = EXCLUDED.metadata;
  ELSE
    UPDATE pandora_memory_native.always_on_guardian_incidents
    SET status = 'resolved', resolved_at = v_now
    WHERE incident_key = 'queue:dead_letter_present' AND status = 'open';
  END IF;

  IF v_oldest_age > 900 THEN
    INSERT INTO pandora_memory_native.always_on_guardian_incidents (
      incident_key, severity, category, title, detail, status, opened_at, last_seen_at, resolved_at, metadata
    ) VALUES (
      'queue:stale_backlog', 'warning', 'queue',
      format('Unprocessed Memory inbox item waiting %s seconds', v_oldest_age),
      'Queue drain has not cleared the oldest inbox event within the 15-minute target.',
      'open', v_now, v_now, NULL, jsonb_build_object('oldest_unprocessed_age_seconds', v_oldest_age, 'queue_depth', v_queue_depth)
    )
    ON CONFLICT (incident_key) DO UPDATE SET
      detail = EXCLUDED.detail, status = 'open', last_seen_at = v_now, resolved_at = NULL, metadata = EXCLUDED.metadata;
  ELSE
    UPDATE pandora_memory_native.always_on_guardian_incidents
    SET status = 'resolved', resolved_at = v_now
    WHERE incident_key = 'queue:stale_backlog' AND status = 'open';
  END IF;

  IF v_last_scholar IS NULL OR v_last_scholar < v_now - interval '60 minutes' THEN
    INSERT INTO pandora_memory_native.always_on_guardian_incidents (
      incident_key, severity, category, title, detail, status, opened_at, last_seen_at, resolved_at, metadata
    ) VALUES (
      'scholar:heartbeat_overdue', 'warning', 'scheduler',
      'Memory Scholar has not completed a pass in over 60 minutes',
      'Verify pg_cron job pandora-memory-always-on-scholar.',
      'open', v_now, v_now, NULL, jsonb_build_object('last_scholar_run_at', v_last_scholar)
    )
    ON CONFLICT (incident_key) DO UPDATE SET
      status = 'open', last_seen_at = v_now, resolved_at = NULL, metadata = EXCLUDED.metadata;
  ELSE
    UPDATE pandora_memory_native.always_on_guardian_incidents
    SET status = 'resolved', resolved_at = v_now
    WHERE incident_key = 'scholar:heartbeat_overdue' AND status = 'open';
  END IF;

  SELECT count(*)::integer INTO v_open_incidents
  FROM pandora_memory_native.always_on_guardian_incidents
  WHERE status = 'open';

  IF v_dead_letter_count > 0 THEN
    v_status := 'critical';
  ELSIF v_open_incidents > 0 OR v_retry_count > 0 THEN
    v_status := 'degraded';
  ELSE
    v_status := 'healthy';
  END IF;

  INSERT INTO pandora_memory_native.always_on_guardian_heartbeats (
    checked_at, overall_status, queue_depth, oldest_unprocessed_age_seconds,
    retry_count, dead_letter_count, open_incidents_count, open_findings_count,
    pending_review_count, canonical_item_count, last_scholar_run_at, details
  ) VALUES (
    v_now, v_status, v_queue_depth, v_oldest_age,
    v_retry_count, v_dead_letter_count, v_open_incidents, v_open_findings,
    v_pending_reviews, v_canonical_count, v_last_scholar,
    jsonb_build_object('scheduler', 'pg_cron', 'mode', 'always_on_v1')
  );

  DELETE FROM pandora_memory_native.always_on_guardian_heartbeats
  WHERE checked_at < v_now - interval '7 days';

  RETURN jsonb_build_object(
    'ok', true,
    'overall_status', v_status,
    'queue_depth', v_queue_depth,
    'oldest_unprocessed_age_seconds', v_oldest_age,
    'retry_count', v_retry_count,
    'dead_letter_count', v_dead_letter_count,
    'open_incidents_count', v_open_incidents,
    'open_findings_count', v_open_findings,
    'pending_review_count', v_pending_reviews,
    'canonical_item_count', v_canonical_count,
    'last_scholar_run_at', v_last_scholar,
    'checked_at', v_now
  );
END;
$$;

REVOKE ALL ON FUNCTION
  pandora_memory_native.always_on_enqueue_event_v1(text, text, text, text, jsonb, text, text, text),
  pandora_memory_native.always_on_drain_queue_v1(integer),
  pandora_memory_native.always_on_scholar_pass_v1(),
  pandora_memory_native.always_on_guardian_check_v1()
FROM PUBLIC, anon, authenticated;

DO $$
DECLARE
  v_jobid bigint;
BEGIN
  FOR v_jobid IN
    SELECT jobid FROM cron.job
    WHERE jobname IN (
      'pandora-memory-always-on-drain',
      'pandora-memory-always-on-guardian',
      'pandora-memory-always-on-scholar'
    )
  LOOP
    PERFORM cron.unschedule(v_jobid);
  END LOOP;

  PERFORM cron.schedule(
    'pandora-memory-always-on-drain',
    '*/2 * * * *',
    'SELECT pandora_memory_native.always_on_drain_queue_v1(25);'
  );
  PERFORM cron.schedule(
    'pandora-memory-always-on-guardian',
    '*/5 * * * *',
    'SELECT pandora_memory_native.always_on_guardian_check_v1();'
  );
  PERFORM cron.schedule(
    'pandora-memory-always-on-scholar',
    '*/15 * * * *',
    'SELECT pandora_memory_native.always_on_scholar_pass_v1();'
  );
END $$;
