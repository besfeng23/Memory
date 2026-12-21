-- OPERATOR-ONLY ACTIVATION ARTIFACT — NOT A SUPABASE MIGRATION.
-- This file intentionally lives outside supabase/migrations so migration replay cannot
-- enable automatic promotion or schedule a worker in another environment.
--
-- Run only after explicit owner approval, against the intended database, using an
-- authorized database-owner connection. The opt-in GUC is a second, deliberate gate:
--
--   PGOPTIONS='-cpandora.allow_live_governance_activation=yes' \
--     psql "$DATABASE_URL" -v ON_ERROR_STOP=1 \
--     -f ops/activation/activate-always-on-memory-governance-v1.sql
--
-- This artifact is the source-controlled record of the Tokyo activation action.
-- It does not run automatically and must never be copied into supabase/migrations.

BEGIN;

DO $activation_guard$
BEGIN
  IF current_setting('pandora.allow_live_governance_activation', true) IS DISTINCT FROM 'yes' THEN
    RAISE EXCEPTION 'GOVERNANCE_ACTIVATION_REQUIRES_EXPLICIT_OPT_IN'
      USING ERRCODE = '42501';
  END IF;

  IF to_regclass('pandora_memory_native.always_on_governance_config') IS NULL THEN
    RAISE EXCEPTION 'GOVERNANCE_CONFIG_TABLE_MISSING';
  END IF;

  IF to_regclass('cron.job') IS NULL THEN
    RAISE EXCEPTION 'PG_CRON_NOT_AVAILABLE';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pandora_memory_native.always_on_governance_config
    WHERE id = 1
  ) THEN
    RAISE EXCEPTION 'GOVERNANCE_CONFIG_ROW_MISSING';
  END IF;
END
$activation_guard$;

UPDATE pandora_memory_native.always_on_governance_config
SET live_promotion_enabled = true,
    updated_at = now(),
    updated_by = 'owner:explicit_ops_activation'
WHERE id = 1;

DO $schedule_governance$
DECLARE
  v_jobid bigint;
BEGIN
  FOR v_jobid IN
    SELECT jobid
    FROM cron.job
    WHERE jobname = 'pandora-memory-always-on-governance'
  LOOP
    PERFORM cron.unschedule(v_jobid);
  END LOOP;

  PERFORM cron.schedule(
    'pandora-memory-always-on-governance',
    '*/2 * * * *',
    'SELECT pandora_memory_native.always_on_governance_pass_v1(false, 15);'
  );
END
$schedule_governance$;

COMMIT;
