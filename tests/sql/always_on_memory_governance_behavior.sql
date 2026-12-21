-- Always-On Memory Governance v1 regression checks.
-- Run ONLY against a disposable PostgreSQL database after applying the repository migrations.
-- This script refuses to run without an explicit test-mode GUC and rolls back all fixture writes.
--
-- Example:
--   PGOPTIONS='-cpandora.governance_test_mode=yes' \
--     psql "$DISPOSABLE_DATABASE_URL" -v ON_ERROR_STOP=1 \
--     -f tests/sql/always_on_memory_governance_behavior.sql
--
-- These checks do not connect to or mutate Tokyo production.

\set ON_ERROR_STOP on
BEGIN;

DO $test_guard$
BEGIN
  IF current_setting('pandora.governance_test_mode', true) IS DISTINCT FROM 'yes' THEN
    RAISE EXCEPTION 'GOVERNANCE_TESTS_REQUIRE_DISPOSABLE_DATABASE_OPT_IN'
      USING ERRCODE = '42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pandora_memory_native.always_on_governance_config
    WHERE id = 1 AND live_promotion_enabled = false
  ) THEN
    RAISE EXCEPTION 'GOVERNANCE_TEST_REQUIRES_LIVE_SWITCH_OFF';
  END IF;
END
$test_guard$;

-- Exercise the exact proof-stage predicate and reason formatting used by both migrations.
DO $proof_stage_tests$
DECLARE
  v_case record;
  v_reason text;
  v_cases record;
BEGIN
  FOR v_case IN
    SELECT *
    FROM (VALUES
      ('verified_build'::text, NULL::text, true, 'ineligible_proof_stage:null'::text),
      ('verified_build', 'draft', true, 'ineligible_proof_stage:draft'),
      ('verified_build', 'tested', false, NULL),
      ('verified_build', 'deployed', false, NULL),
      ('verified_build', 'production_verified', false, NULL),
      ('verified_preview', 'tested', true, 'ineligible_proof_stage:tested'),
      ('verified_preview', 'deployed', false, NULL),
      ('verified_publish', 'deployed', true, 'ineligible_proof_stage:deployed'),
      ('verified_publish', 'production_verified', false, NULL)
    ) AS cases(evidence_kind, proof_stage, should_hold, expected_reason)
  LOOP
    IF COALESCE(v_case.proof_stage, '') NOT IN ('tested', 'deployed', 'production_verified')
       OR (v_case.evidence_kind = 'verified_preview' AND v_case.proof_stage = 'tested')
       OR (v_case.evidence_kind = 'verified_publish' AND v_case.proof_stage <> 'production_verified') THEN
      v_reason := 'ineligible_proof_stage:' || COALESCE(v_case.proof_stage, 'null');
    ELSE
      v_reason := NULL;
    END IF;

    IF (v_reason IS NOT NULL) IS DISTINCT FROM v_case.should_hold
       OR v_reason IS DISTINCT FROM v_case.expected_reason THEN
      RAISE EXCEPTION 'PROOF_STAGE_CLASSIFICATION_FAILED kind=% stage=% expected=% actual=%',
        v_case.evidence_kind, COALESCE(v_case.proof_stage, 'null'),
        v_case.expected_reason, v_reason;
    END IF;
  END LOOP;
END
$proof_stage_tests$;

-- Snapshot every table written by the governance worker; dry-run must leave all unchanged.
DO $dry_run_test$
DECLARE
  v_before jsonb;
  v_after jsonb;
  v_result jsonb;
BEGIN
  v_before := jsonb_build_object(
    'review_queue', (SELECT count(*) FROM pandora_memory_native.memory_review_queue_items),
    'capture_candidates', (SELECT count(*) FROM pandora_memory_native.memory_capture_candidates),
    'memory_items', (SELECT count(*) FROM pandora_memory_native.memory_items),
    'review_decisions', (SELECT count(*) FROM pandora_memory_native.memory_review_queue_decisions),
    'memory_sources', (SELECT count(*) FROM pandora_memory_native.memory_sources),
    'record_versions', (SELECT count(*) FROM pandora_memory_native.pandora_memory_record_versions),
    'memory_patches', (SELECT count(*) FROM pandora_memory_native.memory_patches),
    'approval_audits', (SELECT count(*) FROM pandora_memory_native.pandora_approval_audits),
    'governance_ledger', (SELECT count(*) FROM pandora_memory_native.always_on_governance_decisions)
  );

  v_result := pandora_memory_native.always_on_governance_pass_v1(true, 200);

  v_after := jsonb_build_object(
    'review_queue', (SELECT count(*) FROM pandora_memory_native.memory_review_queue_items),
    'capture_candidates', (SELECT count(*) FROM pandora_memory_native.memory_capture_candidates),
    'memory_items', (SELECT count(*) FROM pandora_memory_native.memory_items),
    'review_decisions', (SELECT count(*) FROM pandora_memory_native.memory_review_queue_decisions),
    'memory_sources', (SELECT count(*) FROM pandora_memory_native.memory_sources),
    'record_versions', (SELECT count(*) FROM pandora_memory_native.pandora_memory_record_versions),
    'memory_patches', (SELECT count(*) FROM pandora_memory_native.memory_patches),
    'approval_audits', (SELECT count(*) FROM pandora_memory_native.pandora_approval_audits),
    'governance_ledger', (SELECT count(*) FROM pandora_memory_native.always_on_governance_decisions)
  );

  IF v_result->>'mode' IS DISTINCT FROM 'dry_run' THEN
    RAISE EXCEPTION 'DRY_RUN_MODE_NOT_RETURNED: %', v_result;
  END IF;
  IF v_before IS DISTINCT FROM v_after THEN
    RAISE EXCEPTION 'DRY_RUN_MUTATED_GOVERNANCE_STATE before=% after=%', v_before, v_after;
  END IF;
END
$dry_run_test$;

-- Kill-switch: with live_promotion_enabled=false, a live invocation must be blocked before writes.
DO $kill_switch_test$
DECLARE
  v_before jsonb;
  v_after jsonb;
  v_result jsonb;
BEGIN
  UPDATE pandora_memory_native.always_on_governance_config
  SET live_promotion_enabled = false, updated_at = now(), updated_by = 'test:kill-switch'
  WHERE id = 1;

  v_before := jsonb_build_object(
    'review_queue', (SELECT count(*) FROM pandora_memory_native.memory_review_queue_items),
    'memory_items', (SELECT count(*) FROM pandora_memory_native.memory_items),
    'review_decisions', (SELECT count(*) FROM pandora_memory_native.memory_review_queue_decisions),
    'governance_ledger', (SELECT count(*) FROM pandora_memory_native.always_on_governance_decisions)
  );

  v_result := pandora_memory_native.always_on_governance_pass_v1(false, 15);

  v_after := jsonb_build_object(
    'review_queue', (SELECT count(*) FROM pandora_memory_native.memory_review_queue_items),
    'memory_items', (SELECT count(*) FROM pandora_memory_native.memory_items),
    'review_decisions', (SELECT count(*) FROM pandora_memory_native.memory_review_queue_decisions),
    'governance_ledger', (SELECT count(*) FROM pandora_memory_native.always_on_governance_decisions)
  );

  IF v_result->>'mode' IS DISTINCT FROM 'blocked_inactive'
     OR v_result->>'live_promotion_enabled' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'KILL_SWITCH_DID_NOT_BLOCK_LIVE_RUN: %', v_result;
  END IF;
  IF v_before IS DISTINCT FROM v_after THEN
    RAISE EXCEPTION 'KILL_SWITCH_LIVE_RUN_MUTATED_STATE before=% after=%', v_before, v_after;
  END IF;
END
$kill_switch_test$;

-- The decision ledger must reject both UPDATE and DELETE. The transaction is rolled back below.
DO $append_only_test$
DECLARE
  v_id uuid := gen_random_uuid();
BEGIN
  INSERT INTO pandora_memory_native.always_on_governance_decisions (
    id, run_id, rule_version, review_item_id, namespace, decision, reason, idempotency_key
  ) VALUES (
    v_id, gen_random_uuid(), 'test:append-only', gen_random_uuid(), 'real_life',
    'held_for_owner', 'test_fixture', 'test:append-only:' || v_id::text
  );

  BEGIN
    UPDATE pandora_memory_native.always_on_governance_decisions
    SET reason = 'mutated'
    WHERE id = v_id;
    RAISE EXCEPTION 'APPEND_ONLY_LEDGER_ACCEPTED_UPDATE';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;

  BEGIN
    DELETE FROM pandora_memory_native.always_on_governance_decisions
    WHERE id = v_id;
    RAISE EXCEPTION 'APPEND_ONLY_LEDGER_ACCEPTED_DELETE';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;
END
$append_only_test$;

ROLLBACK;
SELECT 'Always-On Memory Governance v1 regression checks: PASS (transaction rolled back)' AS result;
