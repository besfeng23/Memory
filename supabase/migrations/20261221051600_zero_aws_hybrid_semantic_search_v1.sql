-- Zero-AWS Smart Hybrid Search Upgrade for Tokyo Pandora Memory (xyefkykwuppbweabvvmk)
-- Uses Postgres English stemming + pg_trgm typo tolerance + pgvector(384) for Supabase built-in gte-small
-- Applied and verified live on Tokyo Supabase xyefkykwuppbweabvvmk on 2026-12-21

BEGIN;

CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;

CREATE TABLE IF NOT EXISTS pandora_memory_native.memory_item_embeddings (
  memory_item_id uuid PRIMARY KEY REFERENCES pandora_memory_native.memory_items(id) ON DELETE CASCADE,
  project_id uuid REFERENCES pandora_memory_native.pandora_projects(id) ON DELETE RESTRICT,
  namespace text NOT NULL DEFAULT 'real_life' CHECK (namespace IN ('real_life', 'au')),
  model_id text NOT NULL DEFAULT 'Supabase/gte-small',
  dimensions integer NOT NULL DEFAULT 384 CHECK (dimensions = 384),
  content_hash text NOT NULL,
  embedding extensions.vector(384) NOT NULL,
  embedded_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS memory_item_embeddings_hnsw_ip_idx
  ON pandora_memory_native.memory_item_embeddings
  USING hnsw (embedding extensions.vector_ip_ops);

CREATE INDEX IF NOT EXISTS memory_item_embeddings_scope_idx
  ON pandora_memory_native.memory_item_embeddings (namespace, project_id);

ALTER TABLE pandora_memory_native.memory_item_embeddings ENABLE ROW LEVEL SECURITY;
ALTER TABLE pandora_memory_native.memory_item_embeddings FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE pandora_memory_native.memory_item_embeddings
FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE pandora_memory_native.memory_item_embeddings
TO pandora_memory_runtime, supabase_read_only_user;

DO $$ BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'pandora_memory_native'
      AND tablename = 'memory_item_embeddings'
      AND policyname = 'runtime_select'
  ) THEN
    CREATE POLICY runtime_select
      ON pandora_memory_native.memory_item_embeddings
      FOR SELECT TO pandora_memory_runtime
      USING (true);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS memory_items_title_trgm_idx
  ON pandora_memory_native.memory_items
  USING gin (title extensions.gin_trgm_ops);

CREATE INDEX IF NOT EXISTS memory_items_body_trgm_idx
  ON pandora_memory_native.memory_items
  USING gin (body extensions.gin_trgm_ops);

CREATE INDEX IF NOT EXISTS memory_items_english_fts_idx
  ON pandora_memory_native.memory_items
  USING gin (
    to_tsvector(
      'english',
      coalesce(title,'') || ' ' || coalesce(body,'') || ' ' || coalesce(source_summary,'') || ' ' || coalesce(promotion_basis,'')
    )
  )
  WHERE is_active = true AND revoked_at IS NULL AND superseded_at IS NULL;

CREATE OR REPLACE FUNCTION pandora_memory_native.memory_pandora_search_scoped_v1(
  p_user_id uuid,
  p_namespace text,
  p_project_id uuid,
  p_principal_key text,
  p_environment text,
  p_terms text[],
  p_canon_statuses text[],
  p_limit integer DEFAULT 12
)
RETURNS TABLE(
  id uuid,
  project_id uuid,
  title text,
  body text,
  confidence numeric,
  source_summary text,
  created_at timestamp with time zone,
  updated_at timestamp with time zone,
  canon_status text,
  memory_type text,
  strength text,
  metadata jsonb,
  record_type text
)
LANGUAGE plpgsql
STABLE
SET search_path TO 'pg_catalog', 'pandora_memory_native', 'extensions'
AS $function$
declare
  v_limit integer := least(greatest(coalesce(p_limit,12),1),50);
  v_allowed text[];
  v_terms text[] := '{}'::text[];
  v_terms_supplied boolean := false;
  v_tsquery tsquery;
  v_tsquery_en tsquery;
  v_term_query tsquery;
  v_term_query_en tsquery;
  v_term text;
begin
  if p_user_id is null
     or p_project_id is null
     or btrim(coalesce(p_principal_key,'')) = ''
     or btrim(coalesce(p_environment,'')) = ''
     or p_namespace not in ('real_life','au')
  then
    raise exception 'memory_pandora_search_invalid_request' using errcode='22023';
  end if;

  if coalesce(cardinality(p_canon_statuses),0) = 0
     or exists (
       select 1
       from unnest(p_canon_statuses) as s(status)
       where status not in ('hard_canon','soft_canon')
     )
  then
    raise exception 'memory_pandora_search_invalid_canon' using errcode='22023';
  end if;

  select g.allowed_record_types
    into v_allowed
  from pandora_memory_native.pandora_project_grants g
  join pandora_memory_native.pandora_projects p
    on p.id = g.project_id
   and p.id = p_project_id
   and p.memory_namespace::text = p_namespace
   and p.lifecycle_status = 'active'
  where g.principal_key = p_principal_key
    and g.project_id = p_project_id
    and g.environment = p_environment
    and g.is_active = true
    and g.can_read = true
    and g.revoked_at is null
  limit 1;

  if not found or coalesce(cardinality(v_allowed),0) = 0 then
    raise exception 'project_not_allowed' using errcode='42501';
  end if;

  foreach v_term in array coalesce(p_terms,'{}'::text[])
  loop
    v_term := btrim(left(v_term,64));
    if length(v_term) < 3 then
      continue;
    end if;
    v_terms := array_append(v_terms, v_term);
    v_term_query := plainto_tsquery('simple', v_term);
    if numnode(v_term_query) > 0 then
      v_tsquery := case when v_tsquery is null then v_term_query else v_tsquery || v_term_query end;
    end if;
    v_term_query_en := plainto_tsquery('english', v_term);
    if numnode(v_term_query_en) > 0 then
      v_tsquery_en := case when v_tsquery_en is null then v_term_query_en else v_tsquery_en || v_term_query_en end;
    end if;
  end loop;
  v_terms_supplied := cardinality(v_terms) > 0;

  return query
  select
    m.id,
    m.project_id,
    m.title,
    m.body,
    m.confidence,
    m.source_summary,
    m.created_at,
    m.updated_at,
    m.canon_status::text,
    m.memory_type::text,
    m.strength::text,
    m.metadata,
    m.record_type
  from pandora_memory_native.memory_items m
  where m.user_id = p_user_id
    and m.namespace::text = p_namespace
    and m.project_id = p_project_id
    and m.is_active = true
    and m.approved_by is not null
    and m.approved_at is not null
    and m.superseded_at is null
    and m.revoked_at is null
    and m.record_type = any(v_allowed)
    and m.canon_status in (
      'hard_canon'::pandora_memory_native.canon_status,
      'soft_canon'::pandora_memory_native.canon_status
    )
    and m.canon_status::text = any(p_canon_statuses)
    and (
      not v_terms_supplied
      or (v_tsquery is not null and to_tsvector('simple', coalesce(m.title,'') || ' ' || coalesce(m.body,'')) @@ v_tsquery)
      or (v_tsquery_en is not null and to_tsvector('english', coalesce(m.title,'') || ' ' || coalesce(m.body,'')) @@ v_tsquery_en)
      or exists (
        select 1 from unnest(v_terms) t
        where extensions.word_similarity(t, left(coalesce(m.title,'') || ' ' || coalesce(m.body,''), 1500)) >= 0.45
      )
    )
  order by
    (
      case when v_tsquery is null then 0::real else ts_rank_cd(to_tsvector('simple', coalesce(m.title,'') || ' ' || coalesce(m.body,'')), v_tsquery)::real * 1.2 end
      + case when v_tsquery_en is null then 0::real else ts_rank_cd(to_tsvector('english', coalesce(m.title,'') || ' ' || coalesce(m.body,'')), v_tsquery_en)::real * 1.0 end
      + case when not v_terms_supplied then 0::real else COALESCE((select max(extensions.word_similarity(t, left(coalesce(m.title,'') || ' ' || coalesce(m.body,''), 1500)))::real from unnest(v_terms) t), 0::real) * 0.5 end
    ) desc,
    m.updated_at desc,
    m.id
  limit v_limit;
end
$function$;

CREATE OR REPLACE FUNCTION pandora_memory_native.memory_task_context_v1(
  p_user_id uuid,
  p_namespace text,
  p_project_id uuid,
  p_principal_key text,
  p_environment text,
  p_intent text,
  p_action_mode text,
  p_consequential boolean DEFAULT false,
  p_terms text[] DEFAULT '{}'::text[],
  p_required_capabilities text[] DEFAULT '{}'::text[],
  p_canon_statuses text[] DEFAULT ARRAY['hard_canon'::text, 'soft_canon'::text],
  p_max_bytes integer DEFAULT 12288,
  p_as_of timestamp with time zone DEFAULT now()
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path TO 'pg_catalog', 'pandora_memory_native', 'extensions'
AS $function$
declare
  v_project pandora_memory_native.pandora_projects%rowtype;
  v_grant pandora_memory_native.pandora_project_grants%rowtype;
  v_allowed text[] := '{}'::text[];
  v_typed_classes constant text[] := array[
    'fact','pattern','policy','procedure','failure_lesson','outcome','provider_performance'
  ]::text[];
  v_intents constant text[] := array[
    'communication','research','coding_building','files','device_operations',
    'business','travel','scheduling','future_capability','general_assistance'
  ]::text[];
  v_action_modes constant text[] := array['no_action','read_only','state_change']::text[];
  v_terms text[] := '{}'::text[];
  v_caps text[] := '{}'::text[];
  v_canon text[] := '{}'::text[];
  v_tsquery tsquery;
  v_tsquery_en tsquery;
  v_term text;
  v_term_query tsquery;
  v_term_query_en tsquery;
  v_policy jsonb := '[]'::jsonb;
  v_advisory jsonb := '[]'::jsonb;
  v_pack jsonb;
  v_hash text;
  v_as_of timestamptz := coalesce(p_as_of, now());
  v_policy_eligible integer := 0;
  v_advisory_eligible integer := 0;
  v_policy_limit integer := 4;
  v_advisory_limit integer := 12;
  v_consequential boolean := coalesce(p_consequential,false);
  v_terms_supplied boolean := false;
  v_warnings jsonb := '[]'::jsonb;
begin
  if p_user_id is null
     or p_project_id is null
     or nullif(btrim(coalesce(p_principal_key,'')),'') is null
     or nullif(btrim(coalesce(p_environment,'')),'') is null
     or p_namespace not in ('real_life','au')
     or not (p_intent = any(v_intents))
     or not (p_action_mode = any(v_action_modes))
     or p_max_bytes not between 4096 and 16384
  then
    raise exception 'memory_task_context_invalid_request' using errcode='22023';
  end if;

  if coalesce(cardinality(p_terms),0) > 12
     or coalesce(cardinality(p_required_capabilities),0) > 16
     or coalesce(cardinality(p_canon_statuses),0) = 0
     or coalesce(cardinality(p_canon_statuses),0) > 2
  then
    raise exception 'memory_task_context_invalid_bounds' using errcode='22023';
  end if;

  select coalesce(array_agg(distinct t order by t),'{}'::text[])
    into v_terms
  from (
    select btrim(left(x,64)) as t
    from unnest(coalesce(p_terms,'{}'::text[])) x
    where length(btrim(x)) between 3 and 64
      and btrim(x) ~ '^[[:alnum:]_.:/+-]+$'
  ) q;
  v_terms_supplied := cardinality(v_terms) > 0;

  select coalesce(array_agg(distinct c order by c),'{}'::text[])
    into v_caps
  from (
    select btrim(x) as c
    from unnest(coalesce(p_required_capabilities,'{}'::text[])) x
    where length(btrim(x)) between 3 and 96
      and btrim(x) ~ '^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$'
  ) q;

  select coalesce(array_agg(distinct s order by s),'{}'::text[])
    into v_canon
  from (
    select btrim(x) as s
    from unnest(coalesce(p_canon_statuses,'{}'::text[])) x
    where btrim(x) in ('hard_canon','soft_canon')
  ) q;
  if cardinality(v_canon) <> cardinality(p_canon_statuses) then
    raise exception 'memory_task_context_invalid_canon' using errcode='22023';
  end if;

  select * into v_project
  from pandora_memory_native.pandora_projects
  where id=p_project_id
    and memory_namespace=p_namespace
    and lifecycle_status='active';
  if not found then
    raise exception 'project_not_allowed' using errcode='42501';
  end if;

  select * into v_grant
  from pandora_memory_native.pandora_project_grants
  where principal_key=p_principal_key
    and project_id=p_project_id
    and environment=p_environment
    and is_active is true
    and can_read is true
    and revoked_at is null
  order by updated_at desc
  limit 1;
  if not found then
    raise exception 'project_not_allowed' using errcode='42501';
  end if;

  select coalesce(array_agg(x order by x),'{}'::text[])
    into v_allowed
  from (
    select distinct x
    from unnest(coalesce(v_grant.allowed_record_types,'{}'::text[])) x
    where x = any(v_typed_classes)
  ) q;

  foreach v_term in array v_terms loop
    v_term_query := plainto_tsquery('simple', v_term);
    if numnode(v_term_query) > 0 then
      v_tsquery := case when v_tsquery is null then v_term_query else v_tsquery || v_term_query end;
    end if;
    v_term_query_en := plainto_tsquery('english', v_term);
    if numnode(v_term_query_en) > 0 then
      v_tsquery_en := case when v_tsquery_en is null then v_term_query_en else v_tsquery_en || v_term_query_en end;
    end if;
  end loop;

  if cardinality(v_allowed)=0 then
    v_warnings := v_warnings || jsonb_build_array('No M5 typed Memory classes are present in this project grant; retrieval remains empty rather than expanding authority.');
  end if;
  if not v_terms_supplied then
    v_warnings := v_warnings || jsonb_build_array('No usable task terms were supplied; bounded class-priority plus recency ordering is used.');
  end if;

  select count(*)::integer into v_policy_eligible
  from pandora_memory_native.memory_items m
  where m.user_id=p_user_id and m.namespace::text=p_namespace and m.project_id=p_project_id
    and m.knowledge_schema_version='m5.v1' and m.record_type='policy' and m.record_type=any(v_allowed)
    and m.is_active is true and m.approved_by is not null and m.approved_at is not null
    and m.revoked_at is null and m.superseded_at is null and m.canon_status::text='hard_canon'
    and m.authority_kind in ('explicit_current_user_instruction','active_explicit_standing_policy')
    and (
      not v_terms_supplied
      or p_action_mode='state_change'
      or (v_tsquery is not null and to_tsvector('simple',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery)
      or (v_tsquery_en is not null and to_tsvector('english',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery_en)
      or exists (select 1 from unnest(v_terms) t where extensions.word_similarity(t, left(coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,''), 1500)) >= 0.45)
    );

  select coalesce(jsonb_agg(item order by text_match desc,sort_at desc,item_id),'[]'::jsonb) into v_policy
  from (
    select m.id item_id, coalesce(m.effective_at,m.updated_at,m.created_at) sort_at,
      (
        (v_tsquery is not null and to_tsvector('simple',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery)
        or (v_tsquery_en is not null and to_tsvector('english',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery_en)
        or (v_terms_supplied and exists (select 1 from unnest(v_terms) t where extensions.word_similarity(t, left(coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,''), 1500)) >= 0.45))
      ) text_match,
      jsonb_strip_nulls(jsonb_build_object(
        'id',m.id,'recordType',m.record_type,'title',left(m.title,180),'canonStatus',m.canon_status::text,
        'memoryType',m.memory_type::text,'knowledgeSchemaVersion',m.knowledge_schema_version,
        'provenanceSemanticSource',m.provenance->>'semanticSource',
        'summary',left(coalesce(nullif(m.source_summary,''),nullif(m.promotion_basis,''),nullif(m.body,''),m.title),560),
        'confidence',m.confidence,'authorityKind',m.authority_kind,'authorityRef',m.authority_ref,
        'evidenceRefs',m.evidence_refs,'observedAt',m.observed_at,'effectiveAt',m.effective_at,
        'promotionBasis',left(m.promotion_basis,420),'authorizationEffect','requires_exact_runtime_scope_validity_revocation_validation',
        'requiresRuntimeAuthorizationValidation',true,
        'taskTextMatch',(
          (v_tsquery is not null and to_tsvector('simple',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery)
          or (v_tsquery_en is not null and to_tsvector('english',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery_en)
          or (v_terms_supplied and exists (select 1 from unnest(v_terms) t where extensions.word_similarity(t, left(coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,''), 1500)) >= 0.45))
        )
      )) item
    from pandora_memory_native.memory_items m
    where m.user_id=p_user_id and m.namespace::text=p_namespace and m.project_id=p_project_id
      and m.knowledge_schema_version='m5.v1' and m.record_type='policy' and m.record_type=any(v_allowed)
      and m.is_active is true and m.approved_by is not null and m.approved_at is not null
      and m.revoked_at is null and m.superseded_at is null and m.canon_status::text='hard_canon'
      and m.authority_kind in ('explicit_current_user_instruction','active_explicit_standing_policy')
      and (
        not v_terms_supplied
        or p_action_mode='state_change'
        or (v_tsquery is not null and to_tsvector('simple',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery)
        or (v_tsquery_en is not null and to_tsvector('english',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery_en)
        or exists (select 1 from unnest(v_terms) t where extensions.word_similarity(t, left(coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,''), 1500)) >= 0.45)
      )
    order by text_match desc,sort_at desc,m.id limit v_policy_limit
  ) ranked;

  select count(*)::integer into v_advisory_eligible
  from pandora_memory_native.memory_items m
  where m.user_id=p_user_id and m.namespace::text=p_namespace and m.project_id=p_project_id
    and m.knowledge_schema_version='m5.v1' and m.record_type<>'policy' and m.record_type=any(v_allowed)
    and m.is_active is true and m.approved_by is not null and m.approved_at is not null
    and m.revoked_at is null and m.superseded_at is null and m.canon_status::text=any(v_canon)
    and (
      not v_terms_supplied
      or (v_tsquery is not null and to_tsvector('simple',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery)
      or (v_tsquery_en is not null and to_tsvector('english',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery_en)
      or exists (select 1 from unnest(v_terms) t where extensions.word_similarity(t, left(coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,''), 1500)) >= 0.45)
    );

  select coalesce(jsonb_agg(item order by score desc,sort_at desc,item_id),'[]'::jsonb) into v_advisory
  from (
    select m.id item_id,coalesce(m.effective_at,m.updated_at,m.created_at) sort_at,
      (case m.record_type
        when 'failure_lesson' then case when v_consequential or p_action_mode='state_change' then 100 else 72 end
        when 'procedure' then case when p_action_mode='state_change' then 90 else 58 end
        when 'fact' then 84
        when 'outcome' then case when p_action_mode='state_change' then 80 else 70 end
        when 'pattern' then case when p_intent in ('communication','business','travel','scheduling','general_assistance') then 66 else 42 end
        when 'provider_performance' then case when p_intent in ('coding_building','future_capability') then 62 else 36 end
        else 0 end
        + coalesce(m.confidence,0)::numeric*10
        + case when v_tsquery is null then 0 else ts_rank_cd(to_tsvector('simple',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')),v_tsquery)::numeric*120 end
        + case when v_tsquery_en is null then 0 else ts_rank_cd(to_tsvector('english',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')),v_tsquery_en)::numeric*90 end
        + case when not v_terms_supplied then 0 else COALESCE((select max(extensions.word_similarity(t, left(coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,''), 1500)))::numeric from unnest(v_terms) t), 0)*45 end
        + greatest(0,18-least(18,floor(extract(epoch from (v_as_of-coalesce(m.effective_at,m.updated_at,m.created_at)))/604800.0))))::numeric(12,4) score,
      jsonb_strip_nulls(jsonb_build_object(
        'id',m.id,'recordType',m.record_type,'title',left(m.title,180),'canonStatus',m.canon_status::text,
        'memoryType',m.memory_type::text,'knowledgeSchemaVersion',m.knowledge_schema_version,
        'provenanceSemanticSource',m.provenance->>'semanticSource',
        'summary',left(coalesce(nullif(m.source_summary,''),nullif(m.promotion_basis,''),nullif(m.body,''),m.title),560),
        'confidence',m.confidence,'authorityKind',m.authority_kind,'authorityRef',m.authority_ref,
        'evidenceRefs',m.evidence_refs,'observedAt',m.observed_at,'effectiveAt',m.effective_at,
        'promotionBasis',left(m.promotion_basis,420),'correctionOf',m.correction_of,
        'relevanceScore',(case m.record_type
          when 'failure_lesson' then case when v_consequential or p_action_mode='state_change' then 100 else 72 end
          when 'procedure' then case when p_action_mode='state_change' then 90 else 58 end
          when 'fact' then 84
          when 'outcome' then case when p_action_mode='state_change' then 80 else 70 end
          when 'pattern' then case when p_intent in ('communication','business','travel','scheduling','general_assistance') then 66 else 42 end
          when 'provider_performance' then case when p_intent in ('coding_building','future_capability') then 62 else 36 end
          else 0 end
          + coalesce(m.confidence,0)::numeric*10
          + case when v_tsquery is null then 0 else ts_rank_cd(to_tsvector('simple',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')),v_tsquery)::numeric*120 end
          + case when v_tsquery_en is null then 0 else ts_rank_cd(to_tsvector('english',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')),v_tsquery_en)::numeric*90 end
          + case when not v_terms_supplied then 0 else COALESCE((select max(extensions.word_similarity(t, left(coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,''), 1500)))::numeric from unnest(v_terms) t), 0)*45 end),
        'authorizationEffect','none'
      )) item
    from pandora_memory_native.memory_items m
    where m.user_id=p_user_id and m.namespace::text=p_namespace and m.project_id=p_project_id
      and m.knowledge_schema_version='m5.v1' and m.record_type<>'policy' and m.record_type=any(v_allowed)
      and m.is_active is true and m.approved_by is not null and m.approved_at is not null
      and m.revoked_at is null and m.superseded_at is null and m.canon_status::text=any(v_canon)
      and (
        not v_terms_supplied
        or (v_tsquery is not null and to_tsvector('simple',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery)
        or (v_tsquery_en is not null and to_tsvector('english',coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,'')||' '||coalesce(m.promotion_basis,'')) @@ v_tsquery_en)
        or exists (select 1 from unnest(v_terms) t where extensions.word_similarity(t, left(coalesce(m.title,'')||' '||coalesce(m.body,'')||' '||coalesce(m.source_summary,''), 1500)) >= 0.45)
      )
    order by score desc,sort_at desc,m.id limit v_advisory_limit
  ) ranked;

  loop
    v_pack := jsonb_build_object(
      'schemaVersion','m5.task-aware-retrieval.v1','status','available','namespace',p_namespace,
      'project',jsonb_build_object('id',v_project.id,'projectKey',v_project.project_key,'name',v_project.canonical_name),
      'task',jsonb_build_object('intent',p_intent,'actionMode',p_action_mode,'consequential',v_consequential,'terms',to_jsonb(v_terms),'requiredCapabilities',to_jsonb(v_caps)),
      'authorization',jsonb_build_object('principalKey',p_principal_key,'environment',p_environment,'canRead',true,'allowedRecordTypes',to_jsonb(v_grant.allowed_record_types),'allowedTypedClasses',to_jsonb(v_allowed),'retrievalDoesNotGrantExecutionAuthority',true),
      'policyMemory',v_policy,'advisoryMemory',v_advisory,
      'counts',jsonb_build_object('eligiblePolicy',v_policy_eligible,'eligibleAdvisory',v_advisory_eligible,'returnedPolicy',jsonb_array_length(v_policy),'returnedAdvisory',jsonb_array_length(v_advisory)),
      'degradation',jsonb_build_object('degraded',(jsonb_array_length(v_policy)<least(v_policy_eligible,v_policy_limit) or jsonb_array_length(v_advisory)<least(v_advisory_eligible,v_advisory_limit)),'omittedPolicy',greatest(v_policy_eligible-jsonb_array_length(v_policy),0),'omittedAdvisory',greatest(v_advisory_eligible-jsonb_array_length(v_advisory),0)),
      'invariants',jsonb_build_object('taskAwareBoundedRetrieval',true,'rawEventsExcluded',true,'advisoryMemoryNeverAuthorizes',true,'policiesSeparatedFromAdvisoryMemory',true,'policyRequiresRuntimeScopeValidityRevocationValidation',true,'similarityNeverDeterminesAuthority',true,'revokedAndSupersededExcludedByDefault',true,'grantExpansionPerformed',false),
      'warnings',v_warnings,'asOf',v_as_of
    );
    exit when octet_length(v_pack::text)<=p_max_bytes-192;
    if jsonb_array_length(v_advisory)>0 then v_advisory:=v_advisory-(jsonb_array_length(v_advisory)-1);
    elsif jsonb_array_length(v_policy)>0 then v_policy:=v_policy-(jsonb_array_length(v_policy)-1);
    else raise exception 'memory_task_context_budget_exceeded' using errcode='54000'; end if;
  end loop;

  v_hash:=encode(extensions.digest(convert_to(v_pack::text,'utf8'),'sha256'),'hex');
  v_pack:=v_pack||jsonb_build_object('contextSha256',v_hash,'maxBytes',p_max_bytes);
  v_pack:=v_pack||jsonb_build_object('byteSize',octet_length(v_pack::text));
  if octet_length(v_pack::text)>p_max_bytes then raise exception 'memory_task_context_budget_exceeded' using errcode='54000'; end if;
  return v_pack;
end;
$function$;

CREATE OR REPLACE FUNCTION pandora_memory_native.memory_semantic_search_v1(
  p_user_id uuid,
  p_namespace text,
  p_project_id uuid,
  p_principal_key text,
  p_environment text,
  p_query_embedding extensions.vector(384),
  p_canon_statuses text[] DEFAULT ARRAY['hard_canon'::text, 'soft_canon'::text],
  p_match_threshold double precision DEFAULT 0.45,
  p_limit integer DEFAULT 12
)
RETURNS TABLE(
  id uuid,
  project_id uuid,
  title text,
  body text,
  confidence numeric,
  source_summary text,
  created_at timestamp with time zone,
  updated_at timestamp with time zone,
  canon_status text,
  memory_type text,
  strength text,
  metadata jsonb,
  record_type text,
  similarity double precision
)
LANGUAGE plpgsql
STABLE
SET search_path TO 'pg_catalog', 'pandora_memory_native', 'extensions'
AS $function$
declare
  v_limit integer := least(greatest(coalesce(p_limit,12),1),50);
  v_allowed text[];
begin
  if p_user_id is null
     or p_project_id is null
     or p_query_embedding is null
     or btrim(coalesce(p_principal_key,'')) = ''
     or btrim(coalesce(p_environment,'')) = ''
     or p_namespace not in ('real_life','au')
  then
    raise exception 'memory_semantic_search_invalid_request' using errcode='22023';
  end if;

  select g.allowed_record_types
    into v_allowed
  from pandora_memory_native.pandora_project_grants g
  join pandora_memory_native.pandora_projects p
    on p.id = g.project_id
   and p.id = p_project_id
   and p.memory_namespace::text = p_namespace
   and p.lifecycle_status = 'active'
  where g.principal_key = p_principal_key
    and g.project_id = p_project_id
    and g.environment = p_environment
    and g.is_active = true
    and g.can_read = true
    and g.revoked_at is null
  limit 1;

  if not found or coalesce(cardinality(v_allowed),0) = 0 then
    raise exception 'project_not_allowed' using errcode='42501';
  end if;

  return query
  select
    m.id,
    m.project_id,
    m.title,
    m.body,
    m.confidence,
    m.source_summary,
    m.created_at,
    m.updated_at,
    m.canon_status::text,
    m.memory_type::text,
    m.strength::text,
    m.metadata,
    m.record_type,
    (-(e.embedding <#> p_query_embedding))::double precision as similarity
  from pandora_memory_native.memory_item_embeddings e
  join pandora_memory_native.memory_items m on m.id = e.memory_item_id
  where m.user_id = p_user_id
    and m.namespace::text = p_namespace
    and m.project_id = p_project_id
    and m.is_active = true
    and m.approved_by is not null
    and m.approved_at is not null
    and m.superseded_at is null
    and m.revoked_at is null
    and m.record_type = any(v_allowed)
    and m.canon_status::text = any(p_canon_statuses)
    and (e.embedding <#> p_query_embedding) < -p_match_threshold
  order by e.embedding <#> p_query_embedding asc, m.updated_at desc
  limit v_limit;
end
$function$;

REVOKE ALL ON FUNCTION pandora_memory_native.memory_semantic_search_v1(uuid, text, uuid, text, text, extensions.vector, text[], double precision, integer)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION pandora_memory_native.memory_semantic_search_v1(uuid, text, uuid, text, text, extensions.vector, text[], double precision, integer)
TO pandora_memory_runtime, supabase_read_only_user;

COMMIT;
