-- Disposable PostgreSQL regression checks for memory retrieval telemetry v1.
-- Run after applying the migration to a disposable database with the native schema
-- and at least one active production principal/project grant. All test writes roll back.
BEGIN;

DO $$
DECLARE
  v_user_id uuid;
  v_project_id uuid;
  v_principal_key text;
  v_environment text;
  v_row_id uuid;
  v_ids uuid[];
  v_saved_count integer;
  v_ungranted_project uuid;
  v_table_oid oid := 'pandora_memory_native.memory_retrieval_telemetry'::regclass;
  v_function_oid oid := 'pandora_memory_native.memory_retrieval_telemetry_append_v1(uuid,text,uuid,text,text,text,uuid[],jsonb)'::regprocedure;
BEGIN
  SELECT sp.memory_user_id, sp.principal_key, sp.environment
    INTO v_user_id, v_principal_key, v_environment
  FROM pandora_memory_native.pandora_service_principals sp
  WHERE sp.principal_key = 'pandora-mcpmaster-production'
    AND sp.is_active
    AND sp.scopes @> ARRAY['memory:read']::text[]
    AND 'real_life' = ANY(sp.allowed_namespaces)
  LIMIT 1;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Missing active disposable test service principal';
  END IF;

  SELECT p.id INTO v_project_id
  FROM pandora_memory_native.pandora_projects p
  JOIN pandora_memory_native.pandora_project_grants g
    ON g.project_id = p.id
   AND g.principal_key = v_principal_key
   AND g.environment = v_environment
   AND g.is_active AND g.can_read AND g.revoked_at IS NULL
  WHERE p.memory_namespace = 'real_life'
    AND p.lifecycle_status = 'active'
  LIMIT 1;

  IF v_project_id IS NULL THEN
    RAISE EXCEPTION 'Missing active disposable test project grant';
  END IF;

  -- Valid append and server-side 50-ID cap.
  SELECT array_agg(gen_random_uuid()) INTO v_ids FROM generate_series(1, 55);
  v_row_id := pandora_memory_native.memory_retrieval_telemetry_append_v1(
    v_user_id, 'real_life', v_project_id, v_principal_key, v_environment,
    repeat('a', 64), v_ids, jsonb_build_object('test', true)
  );

  SELECT cardinality(memory_item_ids) INTO v_saved_count
  FROM pandora_memory_native.memory_retrieval_telemetry WHERE id = v_row_id;
  IF v_saved_count <> 50 THEN
    RAISE EXCEPTION 'Expected 50 stored memory_item_ids, got %', v_saved_count;
  END IF;

  -- Invalid principal and mismatched user are rejected.
  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      v_user_id, 'real_life', v_project_id, 'wrong-principal', v_environment,
      repeat('a', 64), '{}'::uuid[], '{}'::jsonb
    );
    RAISE EXCEPTION 'Expected invalid principal rejection';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      gen_random_uuid(), 'real_life', v_project_id, v_principal_key, v_environment,
      repeat('a', 64), '{}'::uuid[], '{}'::jsonb
    );
    RAISE EXCEPTION 'Expected mismatched user rejection';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- Inactive principal and mismatched environment are rejected.
  UPDATE pandora_memory_native.pandora_service_principals
    SET is_active = false WHERE principal_key = v_principal_key;
  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      v_user_id, 'real_life', v_project_id, v_principal_key, v_environment,
      repeat('a', 64), '{}'::uuid[], '{}'::jsonb
    );
    RAISE EXCEPTION 'Expected inactive principal rejection';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  UPDATE pandora_memory_native.pandora_service_principals
    SET is_active = true WHERE principal_key = v_principal_key;

  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      v_user_id, 'real_life', v_project_id, v_principal_key, v_environment || '-mismatch',
      repeat('a', 64), '{}'::uuid[], '{}'::jsonb
    );
    RAISE EXCEPTION 'Expected environment mismatch rejection';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- Namespace mismatch, missing grant, and nonexistent project are rejected.
  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      v_user_id, 'au', v_project_id, v_principal_key, v_environment,
      repeat('a', 64), '{}'::uuid[], '{}'::jsonb
    );
    RAISE EXCEPTION 'Expected disallowed namespace rejection';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  SELECT p.id INTO v_ungranted_project
  FROM pandora_memory_native.pandora_projects p
  WHERE p.memory_namespace = 'real_life'
    AND p.lifecycle_status = 'active'
    AND NOT EXISTS (
      SELECT 1 FROM pandora_memory_native.pandora_project_grants g
      WHERE g.principal_key = v_principal_key
        AND g.project_id = p.id
        AND g.environment = v_environment
        AND g.is_active AND g.can_read AND g.revoked_at IS NULL
    )
  LIMIT 1;
  IF v_ungranted_project IS NULL THEN
    RAISE EXCEPTION 'Missing ungranted active project fixture for authorization test';
  END IF;
  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      v_user_id, 'real_life', v_ungranted_project, v_principal_key, v_environment,
      repeat('a', 64), '{}'::uuid[], '{}'::jsonb
    );
    RAISE EXCEPTION 'Expected missing project grant rejection';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      v_user_id, 'real_life', gen_random_uuid(), v_principal_key, v_environment,
      repeat('a', 64), '{}'::uuid[], '{}'::jsonb
    );
    RAISE EXCEPTION 'Expected nonexistent project rejection';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- Query hash and metadata bounds are enforced.
  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      v_user_id, 'real_life', v_project_id, v_principal_key, v_environment,
      'not-a-sha256', '{}'::uuid[], '{}'::jsonb
    );
    RAISE EXCEPTION 'Expected invalid query hash rejection';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  BEGIN
    PERFORM pandora_memory_native.memory_retrieval_telemetry_append_v1(
      v_user_id, 'real_life', v_project_id, v_principal_key, v_environment,
      repeat('b', 64), '{}'::uuid[], jsonb_build_object('large', repeat('x', 9000))
    );
    RAISE EXCEPTION 'Expected oversized metadata rejection';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- Immutability trigger must reject both mutation paths with SQLSTATE 55000.
  BEGIN
    UPDATE pandora_memory_native.memory_retrieval_telemetry
      SET metadata = '{}'::jsonb WHERE id = v_row_id;
    RAISE EXCEPTION 'Expected UPDATE rejection';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;

  BEGIN
    DELETE FROM pandora_memory_native.memory_retrieval_telemetry WHERE id = v_row_id;
    RAISE EXCEPTION 'Expected DELETE rejection';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;

  -- Runtime can execute the narrow RPC but has no direct table privileges.
  IF NOT has_function_privilege('pandora_memory_runtime', v_function_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'Runtime role lacks append RPC EXECUTE';
  END IF;
  IF has_function_privilege('anon', v_function_oid, 'EXECUTE')
     OR has_function_privilege('authenticated', v_function_oid, 'EXECUTE')
     OR has_function_privilege('service_role', v_function_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'Append RPC is executable by an unintended role';
  END IF;
  IF NOT (
    SELECT p.prosecdef
       AND p.proconfig @> ARRAY['search_path=pg_catalog, pandora_memory_native']::text[]
    FROM pg_proc p WHERE p.oid = v_function_oid
  ) THEN
    RAISE EXCEPTION 'Append RPC must be SECURITY DEFINER with pinned search_path';
  END IF;
  IF has_table_privilege('pandora_memory_runtime', v_table_oid, 'INSERT')
     OR has_table_privilege('pandora_memory_runtime', v_table_oid, 'UPDATE')
     OR has_table_privilege('pandora_memory_runtime', v_table_oid, 'DELETE')
     OR has_table_privilege('pandora_memory_runtime', v_table_oid, 'TRUNCATE')
     OR has_table_privilege('anon', v_table_oid, 'SELECT')
     OR has_table_privilege('authenticated', v_table_oid, 'SELECT')
     OR has_table_privilege('service_role', v_table_oid, 'SELECT') THEN
    RAISE EXCEPTION 'Unexpected direct table privilege';
  END IF;

  IF (
    SELECT pg_get_userbyid(c.relowner) <> 'postgres'
    FROM pg_class c WHERE c.oid = v_table_oid
  ) THEN
    RAISE EXCEPTION 'Telemetry table owner must be postgres';
  END IF;

  IF (
    SELECT pg_get_userbyid(p.proowner) <> 'postgres' OR NOT p.prosecdef
       OR NOT (p.proconfig @> ARRAY['search_path=pg_catalog, pandora_memory_native']::text[])
    FROM pg_proc p WHERE p.oid = v_function_oid
  ) THEN
    RAISE EXCEPTION 'Append RPC owner, SECURITY DEFINER, or search_path is unsafe';
  END IF;

  IF NOT (
    SELECT c.relrowsecurity AND c.relforcerowsecurity
    FROM pg_class c WHERE c.oid = v_table_oid
  ) THEN
    RAISE EXCEPTION 'RLS is not enabled and forced';
  END IF;

  IF (
    SELECT count(*) FROM pg_indexes
    WHERE schemaname = 'pandora_memory_native'
      AND tablename = 'memory_retrieval_telemetry'
      AND indexname <> 'memory_retrieval_telemetry_pkey'
  ) <> 2 THEN
    RAISE EXCEPTION 'Expected exactly two non-primary telemetry indexes';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_indexes
    WHERE schemaname = 'pandora_memory_native'
      AND tablename = 'memory_retrieval_telemetry'
      AND indexdef ~* '(query_hash|memory_item_ids)'
  ) THEN
    RAISE EXCEPTION 'Sensitive telemetry columns must remain unindexed';
  END IF;
END;
$$;

ROLLBACK;
