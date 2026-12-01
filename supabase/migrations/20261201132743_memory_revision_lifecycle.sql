ALTER TABLE aevum_private.memory_revisions
  ADD COLUMN archived boolean NOT NULL DEFAULT false,
  ADD COLUMN expires_at timestamptz,
  ADD COLUMN idempotency_key uuid,
  ADD COLUMN request_hash bytea,
  ADD UNIQUE (memory_id, idempotency_key);

-- Preserve operational evidence without putting private content or IDs in workspace-visible logs.
CREATE TABLE aevum_private.memory_events (
  memory_id uuid NOT NULL,
  version integer NOT NULL,
  operation text NOT NULL CHECK (operation IN ('stored', 'revised', 'forgotten')),
  agent_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (memory_id, version, operation)
);
ALTER TABLE aevum_private.memory_events ENABLE ROW LEVEL SECURITY;

CREATE TABLE aevum_private.memory_erasures (
  memory_id uuid PRIMARY KEY,
  workspace_id uuid NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  project_id uuid REFERENCES public.projects(id) ON DELETE CASCADE,
  owner_agent_id uuid NOT NULL,
  scope text NOT NULL,
  original_key uuid NOT NULL,
  erase_key uuid NOT NULL,
  erased_version integer NOT NULL,
  UNIQUE (owner_agent_id, original_key)
);
ALTER TABLE aevum_private.memory_erasures ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION aevum_private.memory_view(p_memory_id uuid, p_version integer)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'id', m.id, 'scope', m.scope, 'project_id', m.project_id, 'kind', m.kind,
    'created_at', m.created_at, 'owner_agent_id', m.owner_agent_id, 'version', r.version,
    'content', r.content, 'source', r.source, 'verification', r.verification,
    'authored_by', r.authored_by, 'revised_at', r.created_at,
    'archived', r.archived, 'expires_at', r.expires_at
  )
  FROM aevum_private.memories AS m
  JOIN aevum_private.memory_revisions AS r ON r.memory_id = m.id
  WHERE m.id = p_memory_id AND (p_version IS NULL OR r.version = p_version)
  ORDER BY r.version DESC LIMIT 1;
$$;

DROP FUNCTION public.aevum_memory_get(uuid, uuid);
CREATE FUNCTION public.aevum_memory_get(p_agent_id uuid, p_memory_id uuid, p_version integer DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT aevum_private.memory_view(m.id, p_version)
  FROM aevum_private.memories AS m
  CROSS JOIN LATERAL (
    SELECT r.expires_at FROM aevum_private.memory_revisions AS r WHERE r.memory_id = m.id ORDER BY r.version DESC LIMIT 1
  ) AS latest
  WHERE m.id = p_memory_id AND (latest.expires_at IS NULL OR latest.expires_at > now())
    AND aevum_private.can_access_memory(p_agent_id, m.workspace_id, m.project_id, m.owner_agent_id, m.scope, false);
$$;

ALTER FUNCTION public.aevum_memory_store(uuid, jsonb) SET SCHEMA aevum_private;
REVOKE ALL ON FUNCTION aevum_private.aevum_memory_store(uuid, jsonb) FROM service_role;
CREATE FUNCTION public.aevum_memory_store(p_agent_id uuid, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  result jsonb;
  memory_id uuid;
BEGIN
  -- Serialize store and forget for the same identity so a retry cannot resurrect erased data.
  PERFORM FROM public.agent_keys WHERE id = p_agent_id AND is_active FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF EXISTS (SELECT FROM aevum_private.memory_erasures AS e WHERE e.owner_agent_id = p_agent_id
      AND e.original_key = (p_input->>'idempotency_key')::uuid) THEN
    RAISE SQLSTATE 'AE001';
  END IF;
  result := aevum_private.aevum_memory_store(p_agent_id, p_input);
  IF result IS NULL THEN RETURN NULL; END IF;
  memory_id := (result->>'id')::uuid;
  INSERT INTO aevum_private.memory_events (memory_id, version, operation, agent_id)
  VALUES (memory_id, 1, 'stored', p_agent_id) ON CONFLICT DO NOTHING;
  RETURN aevum_private.memory_view(memory_id, 1);
END;
$$;

CREATE OR REPLACE FUNCTION public.aevum_memory_list(p_agent_id uuid, p_project_id uuid, p_after uuid, p_limit integer)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  WITH page_size AS (SELECT least(greatest(coalesce(p_limit, 10), 1), 20) AS n),
  candidates AS (
    SELECT m.id, m.scope, m.project_id, m.kind, m.created_at, m.owner_agent_id
    FROM aevum_private.memories AS m
    CROSS JOIN LATERAL (
      SELECT r.archived, r.expires_at FROM aevum_private.memory_revisions AS r
      WHERE r.memory_id = m.id ORDER BY r.version DESC LIMIT 1
    ) AS latest
    WHERE m.workspace_id = (SELECT a.workspace_id FROM public.agent_keys AS a WHERE a.id = p_agent_id AND a.is_active)
      AND (p_project_id IS NULL OR m.project_id = p_project_id)
      AND (p_after IS NULL OR m.id > p_after)
      AND NOT latest.archived AND (latest.expires_at IS NULL OR latest.expires_at > now())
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

CREATE FUNCTION public.aevum_memory_update(p_agent_id uuid, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  memory aevum_private.memories;
  latest aevum_private.memory_revisions;
  previous aevum_private.memory_revisions;
  intent_id uuid := (p_input->>'idempotency_key')::uuid;
  intent_hash bytea := sha256(convert_to(p_input::text, 'UTF8'));
BEGIN
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR intent_id IS NULL
      OR (p_input->>'expected_version')::integer IS NULL
      OR p_input - ARRAY['id', 'expected_version', 'idempotency_key', 'content', 'source', 'verification', 'archived', 'expires_at'] <> '{}'::jsonb THEN
    RAISE SQLSTATE '22023';
  END IF;
  PERFORM FROM public.agent_keys WHERE id = p_agent_id AND is_active FOR SHARE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT m.* INTO memory FROM aevum_private.memories AS m
    WHERE m.id = (p_input->>'id')::uuid AND m.owner_agent_id = p_agent_id FOR UPDATE;
  IF NOT FOUND OR NOT aevum_private.can_access_memory(p_agent_id, memory.workspace_id, memory.project_id, memory.owner_agent_id, memory.scope, true) THEN
    RETURN NULL;
  END IF;
  SELECT r.* INTO previous FROM aevum_private.memory_revisions AS r WHERE r.memory_id = memory.id AND r.idempotency_key = intent_id;
  IF FOUND THEN
    IF previous.request_hash <> intent_hash THEN RAISE SQLSTATE 'AE001'; END IF;
    RETURN aevum_private.memory_view(memory.id, previous.version);
  END IF;
  SELECT r.* INTO STRICT latest FROM aevum_private.memory_revisions AS r WHERE r.memory_id = memory.id ORDER BY r.version DESC LIMIT 1;
  IF latest.version <> (p_input->>'expected_version')::integer THEN RAISE SQLSTATE 'AE002'; END IF;
  INSERT INTO aevum_private.memory_revisions
    (memory_id, version, authored_by, content, source, verification, archived, expires_at, idempotency_key, request_hash)
  VALUES (memory.id, latest.version + 1, p_agent_id, coalesce(p_input->>'content', latest.content),
    coalesce(p_input->>'source', latest.source), coalesce(p_input->>'verification', latest.verification),
    coalesce((p_input->>'archived')::boolean, latest.archived),
    CASE WHEN p_input ? 'expires_at' THEN (p_input->>'expires_at')::timestamptz ELSE latest.expires_at END,
    intent_id, intent_hash);
  INSERT INTO aevum_private.memory_events (memory_id, version, operation, agent_id)
  VALUES (memory.id, latest.version + 1, 'revised', p_agent_id);
  RETURN aevum_private.memory_view(memory.id, latest.version + 1);
END;
$$;

CREATE FUNCTION public.aevum_memory_forget(p_agent_id uuid, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  memory aevum_private.memories;
  erased aevum_private.memory_erasures;
  target_id uuid := (p_input->>'id')::uuid;
  intent_id uuid := (p_input->>'idempotency_key')::uuid;
  expected integer := (p_input->>'expected_version')::integer;
  latest_version integer;
BEGIN
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR target_id IS NULL OR intent_id IS NULL OR expected IS NULL
      OR p_input - ARRAY['id', 'expected_version', 'idempotency_key'] <> '{}'::jsonb THEN RAISE SQLSTATE '22023'; END IF;
  PERFORM FROM public.agent_keys WHERE id = p_agent_id AND is_active FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT m.* INTO memory FROM aevum_private.memories AS m WHERE m.id = target_id AND m.owner_agent_id = p_agent_id FOR UPDATE;
  IF NOT FOUND THEN
    SELECT e.* INTO erased FROM aevum_private.memory_erasures AS e WHERE e.memory_id = target_id AND e.owner_agent_id = p_agent_id;
    IF FOUND AND erased.erase_key = intent_id AND erased.erased_version = expected
        AND aevum_private.can_access_memory(p_agent_id, erased.workspace_id, erased.project_id, erased.owner_agent_id, erased.scope, true) THEN
      RETURN jsonb_build_object('id', target_id, 'forgotten', true);
    END IF;
    RETURN NULL;
  END IF;
  IF NOT aevum_private.can_access_memory(p_agent_id, memory.workspace_id, memory.project_id, memory.owner_agent_id, memory.scope, true) THEN
    RETURN NULL;
  END IF;
  SELECT max(r.version) INTO latest_version FROM aevum_private.memory_revisions AS r WHERE r.memory_id = memory.id;
  IF latest_version <> expected THEN RAISE SQLSTATE 'AE002'; END IF;
  INSERT INTO aevum_private.memory_erasures VALUES
    (memory.id, memory.workspace_id, memory.project_id, memory.owner_agent_id, memory.scope, memory.idempotency_key, intent_id, expected);
  INSERT INTO aevum_private.memory_events (memory_id, version, operation, agent_id)
  VALUES (memory.id, latest_version, 'forgotten', p_agent_id);
  DELETE FROM aevum_private.memories WHERE id = memory.id;
  RETURN jsonb_build_object('id', target_id, 'forgotten', true);
END;
$$;

REVOKE ALL ON FUNCTION public.aevum_memory_get(uuid, uuid, integer), public.aevum_memory_store(uuid, jsonb),
  public.aevum_memory_update(uuid, jsonb), public.aevum_memory_forget(uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.aevum_memory_get(uuid, uuid, integer), public.aevum_memory_store(uuid, jsonb),
  public.aevum_memory_update(uuid, jsonb), public.aevum_memory_forget(uuid, jsonb) TO service_role;

NOTIFY pgrst, 'reload schema';
