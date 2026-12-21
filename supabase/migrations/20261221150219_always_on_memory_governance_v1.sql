-- Always-On Memory Governance Engine v1
-- Server-side activation switch (OFF by default), database-enforced append-only decision ledger,
-- deterministic auto-promotion & deduplication with concurrency lock.
-- Applied on Tokyo Supabase xyefkykwuppbweabvvmk via plan 2771b02b-c016-4f82-a5e4-70f0f8cd5855 (2026-12-21T15:02:19Z).

CREATE TABLE IF NOT EXISTS pandora_memory_native.always_on_governance_config (
  id integer PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  live_promotion_enabled boolean NOT NULL DEFAULT false,
  rule_version text NOT NULL DEFAULT 'always_on_governance_v1',
  max_batch_size integer NOT NULL DEFAULT 15 CHECK (max_batch_size BETWEEN 1 AND 50),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by text NOT NULL DEFAULT 'migration:init'
);

INSERT INTO pandora_memory_native.always_on_governance_config (id, live_promotion_enabled, rule_version, max_batch_size, updated_by)
VALUES (1, false, 'always_on_governance_v1', 15, 'migration:20261221_always_on_governance_v1')
ON CONFLICT (id) DO NOTHING;

CREATE TABLE IF NOT EXISTS pandora_memory_native.always_on_governance_decisions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id uuid NOT NULL,
  rule_version text NOT NULL,
  candidate_id uuid,
  review_item_id uuid NOT NULL,
  project_id uuid,
  namespace text NOT NULL CHECK (namespace IN ('real_life', 'au')),
  decision text NOT NULL CHECK (decision IN ('auto_promoted', 'deduplicated_archived', 'held_for_owner')),
  reason text NOT NULL,
  evidence_refs jsonb NOT NULL DEFAULT '[]'::jsonb,
  privacy_scan_version text,
  canonical_memory_item_id uuid,
  idempotency_key text NOT NULL UNIQUE,
  decided_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS always_on_governance_decisions_review_idx
  ON pandora_memory_native.always_on_governance_decisions (review_item_id, decided_at DESC);
CREATE INDEX IF NOT EXISTS always_on_governance_decisions_decision_idx
  ON pandora_memory_native.always_on_governance_decisions (decision, decided_at DESC);

CREATE OR REPLACE FUNCTION pandora_memory_native.always_on_governance_decisions_append_only_fn()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pandora_memory_native
AS $$
BEGIN
  RAISE EXCEPTION 'ALWAYS_ON_GOVERNANCE_LEDGER_APPEND_ONLY: % is forbidden on always_on_governance_decisions', TG_OP
    USING ERRCODE = '55000';
END;
$$;

DROP TRIGGER IF EXISTS trg_always_on_governance_decisions_append_only
  ON pandora_memory_native.always_on_governance_decisions;

CREATE TRIGGER trg_always_on_governance_decisions_append_only
  BEFORE UPDATE OR DELETE ON pandora_memory_native.always_on_governance_decisions
  FOR EACH ROW
  EXECUTE FUNCTION pandora_memory_native.always_on_governance_decisions_append_only_fn();

ALTER TABLE pandora_memory_native.always_on_governance_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_governance_config FORCE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_governance_decisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.always_on_governance_decisions FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  pandora_memory_native.always_on_governance_config,
  pandora_memory_native.always_on_governance_decisions
FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE
  pandora_memory_native.always_on_governance_config,
  pandora_memory_native.always_on_governance_decisions
TO pandora_memory_runtime;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'pandora_memory_native' AND tablename = 'always_on_governance_config' AND policyname = 'runtime_select') THEN
    CREATE POLICY runtime_select ON pandora_memory_native.always_on_governance_config FOR SELECT TO pandora_memory_runtime USING (true);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'pandora_memory_native' AND tablename = 'always_on_governance_decisions' AND policyname = 'runtime_select') THEN
    CREATE POLICY runtime_select ON pandora_memory_native.always_on_governance_decisions FOR SELECT TO pandora_memory_runtime USING (true);
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pandora_memory_native.always_on_governance_pass_v1(
  p_dry_run boolean DEFAULT true,
  p_batch_size integer DEFAULT 20
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pandora_memory_native
AS $$
DECLARE
  v_cfg pandora_memory_native.always_on_governance_config%rowtype;
  v_run_id uuid := gen_random_uuid();
  v_now timestamptz := clock_timestamp();
  v_limit integer;
  v_rec record;
  v_c pandora_memory_native.memory_capture_candidates%rowtype;
  v_r pandora_memory_native.memory_review_queue_items%rowtype;
  v_new_item pandora_memory_native.memory_items%rowtype;
  v_existing_id uuid;
  v_item_id uuid;
  v_decision_id uuid;
  v_correlation text;
  v_actor text;
  v_observed_at timestamptz;
  v_source_type text;
  v_source_locator text;
  v_source_sha text;
  v_provenance jsonb;
  v_content jsonb;
  v_content_hash text;
  v_required_refs text[];
  v_has_sha256 boolean;
  v_evidence_refs jsonb;
  v_decision text;
  v_reason text;
  v_promoted integer := 0;
  v_deduplicated integer := 0;
  v_held integer := 0;
  v_eligible_list jsonb := '[]'::jsonb;
  v_duplicate_list jsonb := '[]'::jsonb;
  v_held_list jsonb := '[]'::jsonb;
  v_promoted_ids jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO v_cfg
  FROM pandora_memory_native.always_on_governance_config
  WHERE id = 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'governance_config_missing');
  END IF;

  IF NOT p_dry_run AND NOT v_cfg.live_promotion_enabled THEN
    RETURN jsonb_build_object(
      'ok', true,
      'mode', 'blocked_inactive',
      'live_promotion_enabled', false,
      'rule_version', v_cfg.rule_version,
      'promoted', 0,
      'deduplicated', 0,
      'held', 0,
      'checked_at', v_now
    );
  END IF;

  IF NOT p_dry_run THEN
    IF NOT pg_try_advisory_xact_lock(hashtextextended('pandora_always_on_governance_v1', 0)) THEN
      RETURN jsonb_build_object(
        'ok', true,
        'mode', 'skipped_locked',
        'rule_version', v_cfg.rule_version,
        'promoted', 0,
        'deduplicated', 0,
        'held', 0,
        'checked_at', v_now
      );
    END IF;
  END IF;

  v_limit := CASE
    WHEN p_dry_run THEN GREATEST(1, LEAST(COALESCE(p_batch_size, 100), 200))
    ELSE GREATEST(1, LEAST(COALESCE(p_batch_size, v_cfg.max_batch_size), v_cfg.max_batch_size))
  END;
  v_actor := 'policy:' || v_cfg.rule_version;

  FOR v_rec IN
    SELECT
      q.id AS review_id,
      c.id AS candidate_id,
      COALESCE(c.project_id, NULLIF(q.source_metadata->>'projectId', '')::uuid) AS resolved_project_id,
      COALESCE(p.project_key, 'unscoped') AS project_key,
      p.lifecycle_status AS project_status,
      q.namespace,
      q.user_id,
      q.candidate_type,
      q.source_ref AS review_source_ref,
      c.source_ref AS candidate_source_ref,
      c.title,
      q.normalized_text,
      c.sensitivity,
      (c.raw_excerpt IS NULL) AS no_raw_excerpt,
      (c.metadata->'privacy_scan_passed' = 'true'::jsonb) AS privacy_scan_passed,
      c.metadata->>'privacy_scan_version' AS privacy_scan_version,
      c.metadata->>'evidence_kind' AS evidence_kind,
      c.metadata->>'proof_stage' AS proof_stage,
      COALESCE(c.metadata->'evidence_refs', q.proposed_evidence_refs, '[]'::jsonb) AS evidence_refs,
      c.metadata->'provenance' AS raw_provenance,
      (q.proposed_correction_of IS NOT NULL OR c.metadata->>'correction_of' IS NOT NULL) AS is_correction,
      (COALESCE(q.proposed_record_type, '') = 'policy' OR COALESCE(q.explicit_policy_authorization, false) = true) AS is_policy,
      EXISTS (
        SELECT 1 FROM pandora_memory_native.pandora_memory_conflicts cf
        WHERE cf.project_id = COALESCE(c.project_id, NULLIF(q.source_metadata->>'projectId', '')::uuid)
          AND cf.status = 'open'
      ) AS has_open_project_conflict
    FROM pandora_memory_native.memory_review_queue_items q
    LEFT JOIN pandora_memory_native.memory_capture_candidates c
      ON c.source_ref = q.source_ref AND c.namespace = q.namespace
    LEFT JOIN pandora_memory_native.pandora_projects p
      ON p.id = COALESCE(c.project_id, NULLIF(q.source_metadata->>'projectId', '')::uuid)
    WHERE q.status = 'pending_review'
    ORDER BY q.created_at ASC, q.id ASC
    LIMIT v_limit
  LOOP
    v_existing_id := NULL;
    IF v_rec.resolved_project_id IS NOT NULL THEN
      SELECT m.id INTO v_existing_id
      FROM pandora_memory_native.memory_items m
      WHERE m.is_active = true
        AND m.revoked_at IS NULL
        AND m.superseded_by IS NULL
        AND m.namespace::text = v_rec.namespace
        AND m.project_id = v_rec.resolved_project_id
        AND (
          (v_rec.candidate_source_ref IS NOT NULL AND m.source_summary = v_rec.candidate_source_ref)
          OR (v_rec.title IS NOT NULL AND lower(btrim(m.title)) = lower(btrim(v_rec.title)))
        )
      ORDER BY m.created_at DESC
      LIMIT 1;
    END IF;

    v_evidence_refs := CASE
      WHEN jsonb_typeof(v_rec.evidence_refs) = 'array' THEN v_rec.evidence_refs
      ELSE '[]'::jsonb
    END;

    v_required_refs := CASE v_rec.evidence_kind
      WHEN 'verified_build' THEN ARRAY['build_job','project_version','verification_run']
      WHEN 'verified_preview' THEN ARRAY['project_version','preview_deployment','verification_run']
      WHEN 'verified_publish' THEN ARRAY['project_version','production_deployment','verification_run']
      WHEN 'verified_repair' THEN ARRAY['repair_attempt','project_version','verification_run']
      ELSE NULL
    END;

    SELECT EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_evidence_refs) ref
      WHERE coalesce(ref->>'sha256', '') ~ '^[0-9a-f]{64}$'
    ) INTO v_has_sha256;

    v_observed_at := NULL;
    BEGIN
      v_observed_at := (v_rec.raw_provenance->>'observed_at')::timestamptz;
    EXCEPTION WHEN OTHERS THEN
      v_observed_at := NULL;
    END;
    v_source_type := NULLIF(btrim(coalesce(v_rec.raw_provenance->>'source_type', '')), '');
    v_source_locator := NULLIF(btrim(coalesce(v_rec.raw_provenance->>'source_locator', '')), '');
    v_source_sha := NULLIF(btrim(coalesce(v_rec.raw_provenance->>'source_sha', '')), '');

    IF v_existing_id IS NOT NULL THEN
      v_decision := 'deduplicated_archived';
      v_reason := 'duplicate_of_active_canon';
    ELSIF v_rec.evidence_kind = 'owner_instruction' THEN
      v_decision := 'held_for_owner';
      v_reason := 'owner_instruction_requires_owner_approval';
    ELSIF v_rec.is_policy THEN
      v_decision := 'held_for_owner';
      v_reason := 'policy_requires_owner_approval';
    ELSIF v_rec.is_correction THEN
      v_decision := 'held_for_owner';
      v_reason := 'correction_requires_owner_approval';
    ELSIF v_rec.has_open_project_conflict THEN
      v_decision := 'held_for_owner';
      v_reason := 'open_conflict_requires_owner_approval';
    ELSIF v_rec.resolved_project_id IS NULL OR v_rec.project_status IS DISTINCT FROM 'active' THEN
      v_decision := 'held_for_owner';
      v_reason := 'missing_or_inactive_project';
    ELSIF v_rec.sensitivity IS DISTINCT FROM 'low' THEN
      v_decision := 'held_for_owner';
      v_reason := 'non_low_sensitivity:' || coalesce(v_rec.sensitivity, 'null');
    ELSIF v_rec.no_raw_excerpt IS DISTINCT FROM true THEN
      v_decision := 'held_for_owner';
      v_reason := 'raw_excerpt_present';
    ELSIF v_rec.privacy_scan_passed IS DISTINCT FROM true THEN
      v_decision := 'held_for_owner';
      v_reason := 'missing_privacy_scan_receipt';
    ELSIF v_required_refs IS NULL THEN
      v_decision := 'held_for_owner';
      v_reason := 'ineligible_or_missing_evidence_kind:' || coalesce(v_rec.evidence_kind, 'null');
    ELSIF COALESCE(v_rec.proof_stage, '') NOT IN ('tested', 'deployed', 'production_verified')
       OR (v_rec.evidence_kind = 'verified_preview' AND v_rec.proof_stage = 'tested')
       OR (v_rec.evidence_kind = 'verified_publish' AND v_rec.proof_stage <> 'production_verified') THEN
      v_decision := 'held_for_owner';
      v_reason := 'ineligible_proof_stage:' || coalesce(v_rec.proof_stage, 'null');
    ELSIF NOT (v_required_refs <@ ARRAY(SELECT value->>'type' FROM jsonb_array_elements(v_evidence_refs)))
       OR NOT v_has_sha256 THEN
      v_decision := 'held_for_owner';
      v_reason := 'incomplete_evidence_refs_or_missing_sha256';
    ELSIF v_observed_at IS NULL OR v_observed_at > v_now + interval '1 minute'
       OR v_source_type IS NULL OR v_source_locator IS NULL THEN
      v_decision := 'held_for_owner';
      v_reason := 'incomplete_provenance';
    ELSE
      v_decision := 'auto_promoted';
      v_reason := 'verified_low_risk_' || v_rec.evidence_kind || '_' || v_rec.proof_stage;
    END IF;

    IF p_dry_run THEN
      IF v_decision = 'auto_promoted' THEN
        v_promoted := v_promoted + 1;
        v_eligible_list := v_eligible_list || jsonb_build_array(jsonb_build_object(
          'candidate_id', v_rec.candidate_id,
          'review_id', v_rec.review_id,
          'project_key', v_rec.project_key,
          'title', left(v_rec.title, 120),
          'evidence_kind', v_rec.evidence_kind,
          'proof_stage', v_rec.proof_stage,
          'privacy_scan_version', v_rec.privacy_scan_version,
          'evidence_ref_count', jsonb_array_length(v_evidence_refs),
          'reason', v_reason
        ));
      ELSIF v_decision = 'deduplicated_archived' THEN
        v_deduplicated := v_deduplicated + 1;
        v_duplicate_list := v_duplicate_list || jsonb_build_array(jsonb_build_object(
          'candidate_id', v_rec.candidate_id,
          'review_id', v_rec.review_id,
          'project_key', v_rec.project_key,
          'existing_canonical_id', v_existing_id,
          'reason', v_reason
        ));
      ELSE
        v_held := v_held + 1;
        v_held_list := v_held_list || jsonb_build_array(jsonb_build_object(
          'review_id', v_rec.review_id,
          'project_key', v_rec.project_key,
          'reason', v_reason
        ));
      END IF;
      CONTINUE;
    END IF;

    -- Live mode (server-side switch confirmed true)
    IF v_decision = 'held_for_owner' THEN
      v_held := v_held + 1;
      INSERT INTO pandora_memory_native.always_on_governance_decisions (
        run_id, rule_version, candidate_id, review_item_id, project_id, namespace,
        decision, reason, evidence_refs, privacy_scan_version, canonical_memory_item_id, idempotency_key, decided_at
      ) VALUES (
        v_run_id, v_cfg.rule_version, v_rec.candidate_id, v_rec.review_id, v_rec.resolved_project_id, v_rec.namespace,
        'held_for_owner', v_reason, v_evidence_refs, v_rec.privacy_scan_version, NULL,
        'hold:' || v_cfg.rule_version || ':' || v_rec.review_id::text || ':' || v_reason, v_now
      )
      ON CONFLICT (idempotency_key) DO NOTHING;
      CONTINUE;
    END IF;

    SELECT * INTO v_r
    FROM pandora_memory_native.memory_review_queue_items
    WHERE id = v_rec.review_id AND status = 'pending_review'
    FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN CONTINUE; END IF;

    IF v_rec.candidate_id IS NOT NULL THEN
      SELECT * INTO v_c
      FROM pandora_memory_native.memory_capture_candidates
      WHERE id = v_rec.candidate_id
      FOR UPDATE SKIP LOCKED;
      IF NOT FOUND THEN CONTINUE; END IF;
    END IF;

    v_decision_id := gen_random_uuid();
    v_correlation := 'auto-gov:' || v_decision_id::text;

    IF v_decision = 'deduplicated_archived' THEN
      INSERT INTO pandora_memory_native.memory_review_queue_decisions (
        id, review_item_id, user_id, namespace, action, from_status, to_status,
        reviewer_context, decision_metadata, created_at
      ) VALUES (
        v_decision_id, v_r.id, v_r.user_id, v_r.namespace, 'archive_duplicate', v_r.status, 'archived',
        jsonb_build_object('actor', v_actor, 'ruleVersion', v_cfg.rule_version, 'runId', v_run_id),
        jsonb_build_object('candidateId', v_rec.candidate_id, 'projectId', v_rec.resolved_project_id, 'existingCanonicalId', v_existing_id, 'reason', v_reason),
        v_now
      );

      UPDATE pandora_memory_native.memory_review_queue_items
      SET status = 'archived',
          archived_at = v_now,
          updated_at = v_now,
          lifecycle_version = lifecycle_version + 1
      WHERE id = v_r.id;

      IF v_rec.candidate_id IS NOT NULL THEN
        UPDATE pandora_memory_native.memory_capture_candidates
        SET status = 'duplicate',
            reviewed_at = v_now
        WHERE id = v_rec.candidate_id;
      END IF;

      INSERT INTO pandora_memory_native.always_on_governance_decisions (
        run_id, rule_version, candidate_id, review_item_id, project_id, namespace,
        decision, reason, evidence_refs, privacy_scan_version, canonical_memory_item_id, idempotency_key, decided_at
      ) VALUES (
        v_run_id, v_cfg.rule_version, v_rec.candidate_id, v_r.id, v_rec.resolved_project_id, v_r.namespace,
        'deduplicated_archived', v_reason, v_evidence_refs, v_rec.privacy_scan_version, v_existing_id,
        'dedup:' || v_r.id::text, v_now
      )
      ON CONFLICT (idempotency_key) DO NOTHING;

      v_deduplicated := v_deduplicated + 1;
      CONTINUE;
    END IF;

    -- Auto-promote eligible low-risk verified outcome
    v_item_id := gen_random_uuid();
    v_provenance := jsonb_build_object(
      'sourceType', v_source_type,
      'sourceLocator', v_source_locator,
      'observedAt', v_observed_at,
      'semanticSource', 'observation',
      'candidateFingerprint', v_r.fingerprint,
      'governanceDecisionId', v_decision_id,
      'governanceRuleVersion', v_cfg.rule_version,
      'sourceSha', v_source_sha
    );
    v_content := jsonb_build_object(
      'project_id', v_rec.resolved_project_id,
      'namespace', v_r.namespace,
      'record_type', 'outcome',
      'title', v_c.title,
      'body', v_r.normalized_text,
      'authority_kind', 'verified_evidence',
      'authority_ref', v_source_locator,
      'provenance', v_provenance,
      'evidence_refs', v_evidence_refs,
      'observed_at', v_observed_at,
      'correction_of', NULL
    );
    v_content_hash := encode(extensions.digest(convert_to(v_content::text, 'UTF8'), 'sha256'), 'hex');

    INSERT INTO pandora_memory_native.memory_items (
      id, user_id, namespace, memory_type, title, body, strength, confidence, canon_status,
      source_summary, metadata, is_active, created_at, updated_at, project_id, record_type,
      content_hash, idempotency_key, ingestion_version, source_type, source_url, source_commit_sha,
      effective_at, created_by, approved_by, approved_at, correlation_id, knowledge_schema_version,
      authority_kind, authority_ref, provenance, evidence_refs, observed_at, promotion_basis,
      correction_of, confidence_basis, lifecycle_version
    ) VALUES (
      v_item_id, v_r.user_id, v_r.namespace::pandora_memory_native.pandora_namespace,
      'business_fact', v_c.title, v_r.normalized_text, 'high', 0.95, 'soft_canon',
      v_r.source_ref,
      jsonb_build_object(
        'governance_contract', v_cfg.rule_version,
        'reviewItemId', v_r.id,
        'candidateId', v_c.id,
        'reviewDecisionId', v_decision_id,
        'proofStage', v_rec.proof_stage,
        'evidenceKind', v_rec.evidence_kind,
        'privacyScanVersion', v_rec.privacy_scan_version
      ),
      true, v_now, v_now, v_rec.resolved_project_id, 'outcome',
      v_content_hash, v_correlation, 1, v_source_type, v_source_locator, v_source_sha,
      v_observed_at, 'workload:pandora-mcpmaster-production', v_actor, v_now, v_correlation, 'm5.v1',
      'verified_evidence', v_source_locator, v_provenance, v_evidence_refs, v_observed_at,
      'Policy-authorized automatic promotion (' || v_reason || '); owner instructions, policies, corrections, sensitive items and conflicts remain owner-gated.',
      NULL, 'Deterministic policy promotion of SHA-256 verified low-risk evidence; grants no execution authority.', 1
    ) RETURNING * INTO v_new_item;

    INSERT INTO pandora_memory_native.memory_sources (
      id, user_id, namespace, memory_item_id, source_type, source_ref, excerpt, confidence, metadata, created_at
    ) VALUES (
      gen_random_uuid(), v_r.user_id, v_r.namespace::pandora_memory_native.pandora_namespace,
      v_item_id, 'other'::pandora_memory_native.evidence_source_type, v_source_locator, NULL, 0.95,
      jsonb_build_object('candidateId', v_c.id, 'reviewItemId', v_r.id, 'governanceDecisionId', v_decision_id, 'evidenceRefs', v_evidence_refs),
      v_now
    );

    INSERT INTO pandora_memory_native.pandora_memory_record_versions (
      id, memory_item_id, version, title, body, canon_status, content_hash, changed_by, change_reason, correlation_id, created_at
    ) VALUES (
      gen_random_uuid(), v_item_id, 1, v_c.title, v_r.normalized_text, 'soft_canon',
      v_content_hash, v_actor, v_reason, v_correlation, v_now
    );

    INSERT INTO pandora_memory_native.memory_patches (
      id, user_id, namespace, memory_item_id, patch_type, reason, before_snapshot, after_snapshot, metadata, created_at
    ) VALUES (
      gen_random_uuid(), v_r.user_id, v_r.namespace::pandora_memory_native.pandora_namespace,
      v_item_id, 'append', v_reason, NULL, to_jsonb(v_new_item),
      jsonb_build_object('governanceDecisionId', v_decision_id, 'ruleVersion', v_cfg.rule_version),
      v_now
    );

    INSERT INTO pandora_memory_native.memory_review_queue_decisions (
      id, review_item_id, user_id, namespace, action, from_status, to_status,
      reviewer_context, decision_metadata, created_at
    ) VALUES (
      v_decision_id, v_r.id, v_r.user_id, v_r.namespace, 'auto_approve', v_r.status, 'approved_for_append',
      jsonb_build_object('actor', v_actor, 'ruleVersion', v_cfg.rule_version, 'runId', v_run_id),
      jsonb_build_object('candidateId', v_c.id, 'projectId', v_rec.resolved_project_id, 'memoryItemId', v_item_id, 'fingerprint', v_r.fingerprint, 'reason', v_reason),
      v_now
    );

    UPDATE pandora_memory_native.memory_review_queue_items
    SET status = 'approved_for_append',
        updated_at = v_now,
        lifecycle_version = lifecycle_version + 1,
        persisted_at = v_now,
        persistence_status = 'persisted',
        persistence_execution_metadata = jsonb_build_object(
          'memoryItemId', v_item_id,
          'projectId', v_rec.resolved_project_id,
          'governanceDecisionId', v_decision_id,
          'ruleVersion', v_cfg.rule_version,
          'idempotencyKey', v_correlation
        )
    WHERE id = v_r.id;

    UPDATE pandora_memory_native.memory_capture_candidates
    SET status = 'approved',
        reviewed_at = v_now
    WHERE id = v_c.id;

    INSERT INTO pandora_memory_native.pandora_approval_audits (
      id, memory_item_id, project_id, action, actor_identity, actor_kind,
      from_state, to_state, reason, correlation_id, created_at
    ) VALUES (
      gen_random_uuid(), v_item_id, v_rec.resolved_project_id, 'auto_approve',
      v_actor, 'authorized_policy', 'pending_review', 'approved_for_append',
      v_reason, v_correlation, v_now
    );

    INSERT INTO pandora_memory_native.always_on_governance_decisions (
      run_id, rule_version, candidate_id, review_item_id, project_id, namespace,
      decision, reason, evidence_refs, privacy_scan_version, canonical_memory_item_id, idempotency_key, decided_at
    ) VALUES (
      v_run_id, v_cfg.rule_version, v_c.id, v_r.id, v_rec.resolved_project_id, v_r.namespace,
      'auto_promoted', v_reason, v_evidence_refs, v_rec.privacy_scan_version, v_item_id,
      'promote:' || v_r.id::text, v_now
    );

    v_promoted := v_promoted + 1;
    v_promoted_ids := v_promoted_ids || jsonb_build_array(jsonb_build_object(
      'candidate_id', v_c.id,
      'review_id', v_r.id,
      'memory_item_id', v_item_id,
      'project_key', v_rec.project_key,
      'reason', v_reason
    ));
  END LOOP;

  RETURN jsonb_build_object(
    'ok', true,
    'mode', CASE WHEN p_dry_run THEN 'dry_run' ELSE 'live' END,
    'live_promotion_enabled', v_cfg.live_promotion_enabled,
    'rule_version', v_cfg.rule_version,
    'run_id', v_run_id,
    'promoted', v_promoted,
    'deduplicated', v_deduplicated,
    'held', v_held,
    'eligible_items', CASE WHEN p_dry_run THEN v_eligible_list ELSE v_promoted_ids END,
    'duplicate_items', v_duplicate_list,
    'checked_at', v_now
  );
END;
$$;

REVOKE ALL ON FUNCTION pandora_memory_native.always_on_governance_decisions_append_only_fn() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION pandora_memory_native.always_on_governance_pass_v1(boolean, integer) FROM PUBLIC, anon, authenticated;
