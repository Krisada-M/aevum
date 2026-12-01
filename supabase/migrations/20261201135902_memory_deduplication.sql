ALTER TABLE aevum_private.memories
  ADD COLUMN tags text[] NOT NULL DEFAULT '{}' CHECK (cardinality(tags) <= 12),
  ADD COLUMN metadata jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(metadata) = 'object' AND octet_length(metadata::text) <= 2048),
  ADD COLUMN sensitivity text NOT NULL DEFAULT 'internal' CHECK (sensitivity IN ('internal', 'restricted')),
  ADD COLUMN supersedes_id uuid REFERENCES aevum_private.memories(id) ON DELETE SET NULL;

-- Retain only the accepted request hash and version so an erased duplicate alias cannot recreate content.
CREATE TABLE aevum_private.memory_store_requests (
  agent_id uuid NOT NULL,
  intent_id uuid NOT NULL,
  workspace_id uuid NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  memory_id uuid NOT NULL,
  version integer NOT NULL,
  request_hash bytea NOT NULL,
  PRIMARY KEY (agent_id, intent_id)
);
ALTER TABLE aevum_private.memory_store_requests ENABLE ROW LEVEL SECURITY;

INSERT INTO aevum_private.memory_store_requests
SELECT owner_agent_id, idempotency_key, workspace_id, id, 1, request_hash FROM aevum_private.memories;

CREATE OR REPLACE FUNCTION aevum_private.memory_view(p_memory_id uuid, p_version integer)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'id', m.id, 'scope', m.scope, 'project_id', m.project_id, 'kind', m.kind,
    'tags', to_jsonb(m.tags), 'metadata', m.metadata, 'sensitivity', m.sensitivity, 'supersedes_id', m.supersedes_id,
    'created_at', m.created_at, 'owner_agent_id', m.owner_agent_id, 'version', r.version,
    'content', r.content, 'source', r.source, 'verification', r.verification,
    'author_type', r.author_type, 'authored_by', r.authored_by, 'revised_at', r.created_at,
    'archived', r.archived, 'expires_at', r.expires_at
  )
  FROM aevum_private.memories AS m
  JOIN aevum_private.memory_revisions AS r ON r.memory_id = m.id
  WHERE m.id = p_memory_id AND (p_version IS NULL OR r.version = p_version)
  ORDER BY r.version DESC LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.aevum_memory_store(p_agent_id uuid, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  ws uuid;
  project uuid := (p_input->>'project_id')::uuid;
  scope_value text := p_input->>'scope';
  intent uuid := (p_input->>'idempotency_key')::uuid;
  digest bytea := sha256(convert_to(p_input::text, 'UTF8'));
  supplied_tags jsonb := coalesce(p_input->'tags', '[]'::jsonb);
  normalized_tags text[];
  meta jsonb := coalesce(p_input->'metadata', '{}'::jsonb);
  classification text := coalesce(p_input->>'sensitivity', 'internal');
  predecessor uuid := (p_input->>'supersedes_id')::uuid;
  predecessor_version integer := (p_input->>'supersedes_version')::integer;
  previous aevum_private.memory_store_requests;
  stored_id uuid;
  stored_version integer;
BEGIN
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR intent IS NULL
    OR p_input - ARRAY['scope', 'project_id', 'kind', 'content', 'source', 'verification', 'idempotency_key',
      'sensitivity', 'metadata', 'tags', 'supersedes_id', 'supersedes_version'] <> '{}'::jsonb
    OR NOT (CASE scope_value WHEN 'private' THEN true WHEN 'workspace' THEN project IS NULL
      WHEN 'project' THEN project IS NOT NULL WHEN 'cross_project' THEN project IS NOT NULL ELSE false END)
    OR (predecessor IS NULL) <> (predecessor_version IS NULL) OR predecessor_version < 1
    OR classification NOT IN ('internal', 'restricted') OR classification = 'restricted' AND scope_value NOT IN ('private', 'project')
    OR jsonb_typeof(meta) IS DISTINCT FROM 'object' OR octet_length(meta::text) > 2048
    OR jsonb_typeof(supplied_tags) IS DISTINCT FROM 'array'
    OR concat_ws(' ', p_input->>'content', p_input->>'source', meta::text, supplied_tags::text)
      ~* '(wb_[0-9a-f-]{36}_[0-9a-f]{64}|-----BEGIN [A-Z ]*PRIVATE KEY-----)' THEN
    RAISE SQLSTATE '22023';
  END IF;
  IF jsonb_array_length(supplied_tags) > 12 OR EXISTS (SELECT FROM jsonb_array_elements(supplied_tags) AS tag
    WHERE jsonb_typeof(tag) <> 'string' OR length(btrim(tag #>> '{}')) NOT BETWEEN 1 AND 40) THEN
    RAISE SQLSTATE '22023';
  END IF;
  IF EXISTS (SELECT FROM jsonb_each(meta) AS field(key, value)
      WHERE length(btrim(key)) NOT BETWEEN 1 AND 48 OR jsonb_typeof(value) <> 'string'
        OR length(btrim(value #>> '{}')) NOT BETWEEN 1 AND 256) THEN
    RAISE SQLSTATE '22023';
  END IF;
  normalized_tags := ARRAY(SELECT DISTINCT btrim(tag) FROM jsonb_array_elements_text(supplied_tags) AS tag ORDER BY btrim(tag));

  -- All writes that can create/erase an origin agent's intent lock the agent key first.
  SELECT a.workspace_id INTO ws FROM public.agent_keys AS a WHERE a.id = p_agent_id AND a.is_active FOR UPDATE;
  IF NOT FOUND OR NOT aevum_private.can_access_memory(p_agent_id, ws, project, p_agent_id, scope_value, true) THEN RETURN NULL; END IF;
  SELECT * INTO previous FROM aevum_private.memory_store_requests WHERE agent_id = p_agent_id AND intent_id = intent;
  IF FOUND THEN
    IF previous.request_hash IS DISTINCT FROM digest OR EXISTS (
      SELECT FROM aevum_private.memory_erasures WHERE memory_id = previous.memory_id AND workspace_id = previous.workspace_id) THEN
      RAISE SQLSTATE 'AE001';
    END IF;
    IF public.aevum_memory_get(p_agent_id, previous.memory_id) IS NULL THEN RETURN NULL; END IF;
    RETURN aevum_private.memory_view(previous.memory_id, previous.version);
  END IF;
  IF EXISTS (SELECT FROM aevum_private.memory_erasures WHERE owner_agent_id = p_agent_id AND original_key = intent) THEN
    RAISE SQLSTATE 'AE001';
  END IF;

  IF predecessor IS NOT NULL THEN
    SELECT m.id, latest.version INTO stored_id, stored_version FROM aevum_private.memories AS m
    CROSS JOIN LATERAL (SELECT r.version, r.archived, r.expires_at FROM aevum_private.memory_revisions AS r
      WHERE r.memory_id = m.id ORDER BY r.version DESC LIMIT 1) AS latest
    WHERE m.id = predecessor AND m.owner_agent_id = p_agent_id AND m.workspace_id = ws AND m.scope = scope_value
      AND m.project_id IS NOT DISTINCT FROM project AND m.kind = p_input->>'kind'
      AND NOT latest.archived AND (latest.expires_at IS NULL OR latest.expires_at > now())
    FOR UPDATE OF m;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF stored_version <> predecessor_version THEN RAISE SQLSTATE 'AE002'; END IF;
    PERFORM public.aevum_memory_update(p_agent_id, jsonb_build_object('id', predecessor, 'expected_version', predecessor_version,
      'archived', true, 'idempotency_key', gen_random_uuid()));
    stored_id := NULL;
  ELSE
    SELECT m.id, latest.version INTO stored_id, stored_version FROM aevum_private.memories AS m
    CROSS JOIN LATERAL (SELECT r.* FROM aevum_private.memory_revisions AS r WHERE r.memory_id = m.id ORDER BY r.version DESC LIMIT 1) AS latest
    WHERE m.owner_agent_id = p_agent_id AND m.workspace_id = ws AND m.scope = scope_value
      AND m.project_id IS NOT DISTINCT FROM project AND m.kind = p_input->>'kind'
      AND m.tags = normalized_tags AND m.sensitivity = classification AND m.metadata = meta
      AND NOT latest.archived AND (latest.expires_at IS NULL OR latest.expires_at > now())
      AND latest.content = p_input->>'content' AND latest.source = p_input->>'source' AND latest.verification = p_input->>'verification'
    ORDER BY m.created_at, m.id LIMIT 1;
  END IF;

  IF stored_id IS NULL THEN
    INSERT INTO aevum_private.memories(workspace_id,project_id,owner_agent_id,scope,kind,idempotency_key,request_hash,
      tags,metadata,sensitivity,supersedes_id)
    VALUES (ws,project,p_agent_id,scope_value,p_input->>'kind',intent,digest,normalized_tags,meta,classification,predecessor)
    RETURNING id INTO stored_id;
    stored_version := 1;
    INSERT INTO aevum_private.memory_revisions(memory_id,version,authored_by,content,source,verification)
    VALUES (stored_id,1,p_agent_id,p_input->>'content',p_input->>'source',p_input->>'verification');
    INSERT INTO aevum_private.memory_events(memory_id,version,operation,agent_id) VALUES (stored_id,1,'stored',p_agent_id);
  END IF;
  INSERT INTO aevum_private.memory_store_requests VALUES (p_agent_id,intent,ws,stored_id,stored_version,digest);
  RETURN aevum_private.memory_view(stored_id,stored_version);
END;
$$;

DROP FUNCTION aevum_private.aevum_memory_store(uuid, jsonb);
NOTIFY pgrst, 'reload schema';
