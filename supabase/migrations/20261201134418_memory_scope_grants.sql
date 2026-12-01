ALTER TABLE aevum_private.memories DROP CONSTRAINT memories_scope_check, DROP CONSTRAINT memories_check;
ALTER TABLE aevum_private.memories ADD CONSTRAINT memories_scope_check CHECK (
  scope = 'private' OR (scope IN ('project', 'cross_project') AND project_id IS NOT NULL)
  OR (scope = 'workspace' AND project_id IS NULL)
);

CREATE TABLE aevum_private.workspace_memory_grants (
  agent_id uuid PRIMARY KEY REFERENCES public.agent_keys(id) ON DELETE CASCADE,
  workspace_id uuid NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  can_write boolean NOT NULL
);
ALTER TABLE aevum_private.workspace_memory_grants ENABLE ROW LEVEL SECURITY;

CREATE TABLE aevum_private.cross_project_memory_grants (
  source_project_id uuid NOT NULL REFERENCES public.projects(id) ON DELETE CASCADE,
  recipient_project_id uuid NOT NULL REFERENCES public.projects(id) ON DELETE CASCADE,
  PRIMARY KEY (source_project_id, recipient_project_id),
  CHECK (source_project_id <> recipient_project_id)
);
ALTER TABLE aevum_private.cross_project_memory_grants ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION public.aevum_set_workspace_memory_grant(p_agent_id uuid, p_access text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE target_workspace uuid;
BEGIN
  IF p_access IS NOT NULL AND p_access NOT IN ('read', 'write') THEN RAISE SQLSTATE '22023'; END IF;
  SELECT w.id INTO target_workspace FROM public.workspaces AS w
  JOIN public.agent_keys AS a ON a.workspace_id = w.id AND a.id = p_agent_id
  WHERE w.owner_id = auth.uid();
  IF NOT FOUND THEN RETURN false; END IF;
  IF p_access IS NULL THEN
    DELETE FROM aevum_private.workspace_memory_grants WHERE agent_id = p_agent_id AND workspace_id = target_workspace;
  ELSE
    INSERT INTO aevum_private.workspace_memory_grants VALUES (p_agent_id, target_workspace, p_access = 'write')
    ON CONFLICT (agent_id) DO UPDATE SET workspace_id = excluded.workspace_id, can_write = excluded.can_write;
  END IF;
  RETURN true;
END;
$$;

CREATE FUNCTION public.aevum_set_cross_project_memory_grant(p_source uuid, p_recipient uuid, p_enabled boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF p_source = p_recipient OR p_enabled IS NULL THEN RAISE SQLSTATE '22023'; END IF;
  IF NOT EXISTS (SELECT FROM public.projects AS source
    JOIN public.projects AS recipient ON recipient.id = p_recipient AND recipient.workspace_id = source.workspace_id
    JOIN public.workspaces AS w ON w.id = source.workspace_id AND w.owner_id = auth.uid()
    WHERE source.id = p_source) THEN RETURN false;
  END IF;
  IF p_enabled THEN
    INSERT INTO aevum_private.cross_project_memory_grants VALUES (p_source, p_recipient) ON CONFLICT DO NOTHING;
  ELSE
    DELETE FROM aevum_private.cross_project_memory_grants WHERE source_project_id = p_source AND recipient_project_id = p_recipient;
  END IF;
  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION aevum_private.can_access_memory(
  p_agent_id uuid, p_workspace uuid, p_project uuid, p_owner uuid, p_scope text, p_write boolean
) RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT FROM public.agent_keys AS a
    WHERE a.id = p_agent_id AND a.is_active AND a.workspace_id = p_workspace AND a.department_id IS NULL
      AND CASE p_scope
        WHEN 'private' THEN p_owner = p_agent_id
        WHEN 'project' THEN p_project IS NOT NULL
        WHEN 'cross_project' THEN EXISTS (SELECT FROM public.projects AS source WHERE source.id = p_project
          AND source.workspace_id = p_workspace AND NOT source.is_archived)
        WHEN 'workspace' THEN p_project IS NULL AND a.project_id IS NULL AND EXISTS (
          SELECT FROM aevum_private.workspace_memory_grants AS g
          WHERE g.agent_id = a.id AND g.workspace_id = p_workspace AND (NOT p_write OR g.can_write))
        ELSE false
      END
      AND (p_scope = 'workspace' AND NOT p_write OR EXISTS (
        SELECT FROM public.agent_permissions AS ap
        JOIN public.projects AS p ON p.id = ap.project_id AND p.workspace_id = p_workspace AND NOT p.is_archived
        WHERE ap.agent_key_id = a.id AND ap.workspace_id = p_workspace AND ap.department_id IS NULL
          AND (a.project_id IS NULL OR a.project_id = p.id AND (p_project IS NOT NULL OR p_scope = 'workspace'))
          AND ap.can_read AND (NOT p_write OR ap.can_create)
          AND (p_project IS NULL OR p.id = p_project OR p_scope = 'cross_project' AND NOT p_write AND EXISTS (
            SELECT FROM aevum_private.cross_project_memory_grants AS g
            WHERE g.source_project_id = p_project AND g.recipient_project_id = p.id))
      ))
  );
$$;

CREATE OR REPLACE FUNCTION aevum_private.aevum_memory_store(p_agent_id uuid, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  workspace uuid;
  project uuid := (p_input->>'project_id')::uuid;
  request_key uuid := (p_input->>'idempotency_key')::uuid;
  request_hash bytea := sha256(convert_to(p_input::text, 'UTF8'));
  previous_hash bytea;
  memory_id uuid;
BEGIN
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR request_key IS NULL
    OR p_input - ARRAY['scope', 'project_id', 'kind', 'content', 'source', 'verification', 'idempotency_key'] <> '{}'::jsonb
    OR NOT (CASE p_input->>'scope' WHEN 'private' THEN true WHEN 'workspace' THEN project IS NULL
      WHEN 'project' THEN project IS NOT NULL WHEN 'cross_project' THEN project IS NOT NULL ELSE false END) THEN
    RAISE SQLSTATE '22023';
  END IF;

  SELECT a.workspace_id INTO workspace FROM public.agent_keys AS a WHERE a.id = p_agent_id AND a.is_active FOR SHARE;
  IF NOT FOUND OR NOT aevum_private.can_access_memory(p_agent_id, workspace, project, p_agent_id, p_input->>'scope', true) THEN
    RETURN NULL;
  END IF;

  INSERT INTO aevum_private.memories (workspace_id, project_id, owner_agent_id, scope, kind, idempotency_key, request_hash)
  VALUES (workspace, project, p_agent_id, p_input->>'scope', p_input->>'kind', request_key, request_hash)
  ON CONFLICT (owner_agent_id, idempotency_key) DO NOTHING RETURNING id INTO memory_id;
  IF FOUND THEN
    INSERT INTO aevum_private.memory_revisions (memory_id, version, authored_by, content, source, verification)
    VALUES (memory_id, 1, p_agent_id, p_input->>'content', p_input->>'source', p_input->>'verification');
  ELSE
    SELECT m.id, m.request_hash INTO STRICT memory_id, previous_hash FROM aevum_private.memories AS m
    WHERE m.owner_agent_id = p_agent_id AND m.idempotency_key = request_key;
    IF previous_hash <> request_hash THEN RAISE SQLSTATE 'AE001'; END IF;
  END IF;

  RETURN public.aevum_memory_get(p_agent_id, memory_id);
END;
$$;

REVOKE ALL ON FUNCTION public.aevum_set_workspace_memory_grant(uuid, text),
  public.aevum_set_cross_project_memory_grant(uuid, uuid, boolean) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.aevum_set_workspace_memory_grant(uuid, text),
  public.aevum_set_cross_project_memory_grant(uuid, uuid, boolean) TO authenticated;

NOTIFY pgrst, 'reload schema';
