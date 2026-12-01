CREATE SCHEMA aevum_private;
REVOKE ALL ON SCHEMA aevum_private FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE aevum_private.memories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id uuid NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  project_id uuid REFERENCES public.projects(id) ON DELETE CASCADE,
  owner_agent_id uuid NOT NULL,
  scope text NOT NULL CHECK (scope IN ('private', 'project')),
  kind text NOT NULL CHECK (kind IN ('semantic', 'episodic', 'procedural', 'decision', 'lesson', 'preference', 'handoff', 'evidence')),
  idempotency_key uuid NOT NULL,
  request_hash bytea NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (owner_agent_id, idempotency_key),
  CHECK (scope = 'private' OR project_id IS NOT NULL)
);
CREATE INDEX ON aevum_private.memories (workspace_id, id);
ALTER TABLE aevum_private.memories ENABLE ROW LEVEL SECURITY;

CREATE TABLE aevum_private.memory_revisions (
  memory_id uuid NOT NULL REFERENCES aevum_private.memories(id) ON DELETE CASCADE,
  version integer NOT NULL CHECK (version > 0),
  authored_by uuid NOT NULL,
  content text NOT NULL CHECK (length(btrim(content)) > 0 AND octet_length(content) <= 8192),
  source text NOT NULL CHECK (length(btrim(source)) > 0 AND octet_length(source) <= 2048),
  verification text NOT NULL CHECK (verification IN ('verified', 'reported', 'inferred', 'hypothesis')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (memory_id, version)
);
ALTER TABLE aevum_private.memory_revisions ENABLE ROW LEVEL SECURITY;

-- No memory is departmental: department grants cannot authorize project-wide memory.
CREATE FUNCTION aevum_private.can_access_memory(
  p_agent_id uuid, p_workspace uuid, p_project uuid, p_owner uuid, p_scope text, p_write boolean
) RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT (p_scope = 'project' AND p_project IS NOT NULL OR p_scope = 'private' AND p_owner = p_agent_id)
    AND EXISTS (
      SELECT 1 FROM public.agent_keys AS a
      JOIN public.agent_permissions AS ap
        ON ap.agent_key_id = a.id AND ap.workspace_id = a.workspace_id
      JOIN public.projects AS p ON p.id = ap.project_id AND p.workspace_id = a.workspace_id
      WHERE a.id = p_agent_id AND a.is_active AND a.workspace_id = p_workspace
        AND a.department_id IS NULL AND ap.department_id IS NULL AND NOT p.is_archived
        AND (a.project_id IS NULL OR a.project_id = p_project)
        AND (p_project IS NULL OR p.id = p_project)
        AND ap.can_read AND (NOT p_write OR ap.can_create)
    );
$$;

CREATE FUNCTION public.aevum_memory_get(p_agent_id uuid, p_memory_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'id', m.id, 'scope', m.scope, 'project_id', m.project_id, 'kind', m.kind,
    'created_at', m.created_at, 'owner_agent_id', m.owner_agent_id, 'version', r.version,
    'content', r.content, 'source', r.source, 'verification', r.verification,
    'authored_by', r.authored_by, 'revised_at', r.created_at
  )
  FROM aevum_private.memories AS m
  JOIN aevum_private.memory_revisions AS r ON r.memory_id = m.id
  WHERE m.id = p_memory_id
    AND aevum_private.can_access_memory(p_agent_id, m.workspace_id, m.project_id, m.owner_agent_id, m.scope, false)
  ORDER BY r.version DESC LIMIT 1;
$$;

CREATE FUNCTION public.aevum_memory_store(p_agent_id uuid, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  workspace uuid;
  project uuid;
  request_key uuid;
  request_hash bytea;
  previous_hash bytea;
  memory_id uuid;
BEGIN
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object'
    OR p_input->>'scope' IS NULL OR p_input->>'scope' NOT IN ('project', 'private') THEN
    RAISE SQLSTATE '22023';
  END IF;
  IF p_input - ARRAY['scope', 'project_id', 'kind', 'content', 'source', 'verification', 'idempotency_key'] <> '{}'::jsonb THEN
    RAISE SQLSTATE '22023';
  END IF;
  project := (p_input->>'project_id')::uuid;
  request_key := (p_input->>'idempotency_key')::uuid;
  IF request_key IS NULL OR (p_input->>'scope' = 'project' AND project IS NULL) THEN
    RAISE SQLSTATE '22023';
  END IF;

  SELECT a.workspace_id INTO workspace FROM public.agent_keys AS a WHERE a.id = p_agent_id AND a.is_active FOR SHARE;
  IF NOT FOUND OR NOT aevum_private.can_access_memory(p_agent_id, workspace, project, p_agent_id, p_input->>'scope', true) THEN
    RETURN NULL;
  END IF;

  request_hash := sha256(convert_to(p_input::text, 'UTF8'));
  INSERT INTO aevum_private.memories (workspace_id, project_id, owner_agent_id, scope, kind, idempotency_key, request_hash)
  VALUES (workspace, project, p_agent_id, p_input->>'scope', p_input->>'kind', request_key, request_hash)
  ON CONFLICT (owner_agent_id, idempotency_key) DO NOTHING RETURNING id INTO memory_id;
  IF FOUND THEN
    INSERT INTO aevum_private.memory_revisions (memory_id, version, authored_by, content, source, verification)
    VALUES (memory_id, 1, p_agent_id, p_input->>'content', p_input->>'source', p_input->>'verification');
  ELSE
    SELECT m.id, m.request_hash INTO STRICT memory_id, previous_hash FROM aevum_private.memories AS m
    WHERE m.owner_agent_id = p_agent_id AND m.idempotency_key = request_key;
    IF previous_hash <> request_hash THEN
      RAISE SQLSTATE 'AE001';
    END IF;
  END IF;

  RETURN public.aevum_memory_get(p_agent_id, memory_id);
END;
$$;

CREATE FUNCTION public.aevum_memory_list(p_agent_id uuid, p_project_id uuid, p_after uuid, p_limit integer)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  WITH page_size AS (SELECT least(greatest(coalesce(p_limit, 10), 1), 20) AS n),
  candidates AS (
    SELECT m.id, m.scope, m.project_id, m.kind, m.created_at, m.owner_agent_id
    FROM aevum_private.memories AS m
    WHERE m.workspace_id = (SELECT a.workspace_id FROM public.agent_keys AS a WHERE a.id = p_agent_id AND a.is_active)
      AND (p_project_id IS NULL OR m.project_id = p_project_id)
      AND (p_after IS NULL OR m.id > p_after)
      AND aevum_private.can_access_memory(p_agent_id, m.workspace_id, m.project_id, m.owner_agent_id, m.scope, false)
    ORDER BY m.id LIMIT (SELECT n + 1 FROM page_size)
  ),
  page AS (SELECT * FROM candidates ORDER BY id LIMIT (SELECT n FROM page_size))
  SELECT jsonb_build_object(
    'items', coalesce(jsonb_agg(to_jsonb(page) ORDER BY page.id), '[]'::jsonb),
    'next_cursor', CASE WHEN (SELECT count(*) FROM candidates) > (SELECT n FROM page_size)
      THEN (SELECT id FROM page ORDER BY id DESC LIMIT 1) END
  ) FROM page;
$$;

REVOKE ALL ON FUNCTION public.aevum_memory_store(uuid, jsonb), public.aevum_memory_get(uuid, uuid),
  public.aevum_memory_list(uuid, uuid, uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.aevum_memory_store(uuid, jsonb), public.aevum_memory_get(uuid, uuid),
  public.aevum_memory_list(uuid, uuid, uuid, integer) TO service_role;

NOTIFY pgrst, 'reload schema';
