-- Append-only, project-scoped retrieval telemetry for the native Tokyo runtime.
-- This migration is intentionally portable; it does not activate or deploy anything.

CREATE TABLE IF NOT EXISTS pandora_memory_native.memory_retrieval_telemetry (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  namespace text NOT NULL CHECK (namespace IN ('real_life', 'au')),
  project_id uuid NOT NULL
    REFERENCES pandora_memory_native.pandora_projects(id) ON DELETE RESTRICT,
  query_hash text NOT NULL,
  memory_item_ids uuid[] NOT NULL DEFAULT '{}'::uuid[],
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE pandora_memory_native.memory_retrieval_telemetry OWNER TO postgres;

CREATE INDEX IF NOT EXISTS memory_retrieval_telemetry_user_created_idx
  ON pandora_memory_native.memory_retrieval_telemetry (user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS memory_retrieval_telemetry_project_created_idx
  ON pandora_memory_native.memory_retrieval_telemetry (project_id, created_at DESC);

ALTER TABLE pandora_memory_native.memory_retrieval_telemetry
  ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.memory_retrieval_telemetry
  FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE pandora_memory_native.memory_retrieval_telemetry
  FROM PUBLIC, anon, authenticated, pandora_memory_runtime, service_role;

CREATE OR REPLACE FUNCTION pandora_memory_native.memory_retrieval_telemetry_reject_mutation_v1()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pandora_memory_native
AS $$
BEGIN
  RAISE EXCEPTION USING
    ERRCODE = '55000',
    MESSAGE = 'OPS_MEMORY_RETRIEVAL_TELEMETRY_APPEND_ONLY';
END;
$$;

ALTER FUNCTION pandora_memory_native.memory_retrieval_telemetry_reject_mutation_v1() OWNER TO postgres;

REVOKE ALL ON FUNCTION
  pandora_memory_native.memory_retrieval_telemetry_reject_mutation_v1()
  FROM PUBLIC, anon, authenticated, pandora_memory_runtime, service_role;

DROP TRIGGER IF EXISTS memory_retrieval_telemetry_append_only
  ON pandora_memory_native.memory_retrieval_telemetry;

CREATE TRIGGER memory_retrieval_telemetry_append_only
  BEFORE UPDATE OR DELETE ON pandora_memory_native.memory_retrieval_telemetry
  FOR EACH ROW
  EXECUTE FUNCTION pandora_memory_native.memory_retrieval_telemetry_reject_mutation_v1();

CREATE OR REPLACE FUNCTION pandora_memory_native.memory_retrieval_telemetry_append_v1(
  p_user_id uuid,
  p_namespace text,
  p_project_id uuid,
  p_principal_key text,
  p_environment text,
  p_query_hash text,
  p_memory_item_ids uuid[],
  p_metadata jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pandora_memory_native
AS $$
DECLARE
  v_id uuid;
  v_memory_item_ids uuid[];
  v_metadata jsonb;
BEGIN
  IF p_principal_key IS DISTINCT FROM 'pandora-mcpmaster-production'
     OR p_environment IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'OPS_MEMORY_RETRIEVAL_TELEMETRY_PRINCIPAL_DENIED';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pandora_memory_native.pandora_service_principals sp
    WHERE sp.principal_key = p_principal_key
      AND sp.memory_user_id = p_user_id
      AND sp.environment = p_environment
      AND sp.is_active
      AND sp.scopes @> ARRAY['memory:read']::text[]
      AND p_namespace = ANY(sp.allowed_namespaces)
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'OPS_MEMORY_RETRIEVAL_TELEMETRY_PRINCIPAL_DENIED';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pandora_memory_native.pandora_projects p
    WHERE p.id = p_project_id
      AND p.memory_namespace = p_namespace
      AND p.lifecycle_status = 'active'
  ) OR NOT EXISTS (
    SELECT 1
    FROM pandora_memory_native.pandora_project_grants g
    WHERE g.principal_key = p_principal_key
      AND g.project_id = p_project_id
      AND g.environment = p_environment
      AND g.is_active
      AND g.can_read
      AND g.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'OPS_MEMORY_RETRIEVAL_TELEMETRY_PROJECT_DENIED';
  END IF;

  IF p_query_hash IS NULL OR p_query_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'OPS_MEMORY_RETRIEVAL_TELEMETRY_INVALID_QUERY_HASH';
  END IF;

  -- UNNEST flattens even a multidimensional UUID array before enforcing the 50-item cap.
  v_memory_item_ids := ARRAY(
    SELECT item_id
    FROM unnest(coalesce(p_memory_item_ids, '{}'::uuid[]))
      WITH ORDINALITY AS items(item_id, ordinal)
    ORDER BY ordinal
    LIMIT 50
  );
  v_metadata := coalesce(p_metadata, '{}'::jsonb);

  IF jsonb_typeof(v_metadata) <> 'object'
     OR octet_length(v_metadata::text) > 8192 THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'OPS_MEMORY_RETRIEVAL_TELEMETRY_INVALID_METADATA';
  END IF;

  INSERT INTO pandora_memory_native.memory_retrieval_telemetry (
    user_id, namespace, project_id, query_hash, memory_item_ids, metadata
  )
  VALUES (
    p_user_id, p_namespace, p_project_id, p_query_hash,
    v_memory_item_ids, v_metadata
  )
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$$;

ALTER FUNCTION pandora_memory_native.memory_retrieval_telemetry_append_v1(
  uuid, text, uuid, text, text, text, uuid[], jsonb
) OWNER TO postgres;

REVOKE ALL ON FUNCTION pandora_memory_native.memory_retrieval_telemetry_append_v1(
  uuid, text, uuid, text, text, text, uuid[], jsonb
) FROM PUBLIC, anon, authenticated, service_role;

GRANT USAGE ON SCHEMA pandora_memory_native TO pandora_memory_runtime;
GRANT EXECUTE ON FUNCTION pandora_memory_native.memory_retrieval_telemetry_append_v1(
  uuid, text, uuid, text, text, text, uuid[], jsonb
) TO pandora_memory_runtime;
