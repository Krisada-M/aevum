ALTER TABLE aevum_private.memory_revisions ADD COLUMN author_type text NOT NULL DEFAULT 'agent' CHECK (author_type IN ('agent', 'human'));
ALTER TABLE aevum_private.memory_events ADD COLUMN actor_type text NOT NULL DEFAULT 'agent' CHECK (actor_type IN ('agent', 'human'));
ALTER TABLE aevum_private.memory_erasures ADD COLUMN erased_by_human uuid;

CREATE OR REPLACE FUNCTION aevum_private.memory_view(p_memory_id uuid, p_version integer)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'id', m.id, 'scope', m.scope, 'project_id', m.project_id, 'kind', m.kind,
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

CREATE FUNCTION aevum_private.can_review_memory(p_workspace uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT EXISTS (SELECT FROM public.workspaces WHERE id = p_workspace AND owner_id = auth.uid());
$$;

CREATE FUNCTION public.aevum_review_memory_list(p_workspace uuid, p_project uuid, p_query text, p_offset integer,
  p_model text DEFAULT NULL, p_embedding jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  query text := nullif(btrim(p_query), '');
  query_vector extensions.vector;
BEGIN
  IF NOT aevum_private.can_review_memory(p_workspace) THEN RETURN NULL; END IF;
  IF p_project IS NOT NULL AND NOT EXISTS (SELECT FROM public.projects WHERE id = p_project AND workspace_id = p_workspace) THEN
    RETURN NULL;
  END IF;
  IF octet_length(query) > 1024 OR p_offset NOT BETWEEN 0 AND 10000
      OR (p_model IS NULL) <> (p_embedding IS NULL) THEN RAISE SQLSTATE '22023'; END IF;
  IF p_model IS NOT NULL THEN
    query_vector := p_embedding::text::extensions.vector;
    IF p_model !~ '^[a-zA-Z0-9._/@:-]{1,128}$' OR extensions.vector_dims(query_vector) > 4096
      OR extensions.vector_norm(query_vector) = 0 THEN RAISE SQLSTATE '22023'; END IF;
  END IF;

  RETURN (
    WITH permitted AS MATERIALIZED (
      SELECT m.id, m.kind, m.scope, m.project_id, r.version, r.content, r.created_at, r.archived, r.verification
      FROM aevum_private.memories AS m
      CROSS JOIN LATERAL (SELECT rev.* FROM aevum_private.memory_revisions AS rev WHERE rev.memory_id = m.id ORDER BY version DESC LIMIT 1) AS r
      WHERE m.workspace_id = p_workspace AND m.scope <> 'private'
        AND (p_project IS NULL OR m.project_id = p_project) AND (r.expires_at IS NULL OR r.expires_at > now())
    ), matches AS (
      SELECT m.*, CASE WHEN e.embedding IS NOT NULL AND extensions.vector_dims(e.embedding) = extensions.vector_dims(query_vector)
        THEN e.embedding OPERATOR(extensions.<=>) query_vector END AS distance
      FROM permitted AS m LEFT JOIN aevum_private.memory_embeddings AS e
        ON e.memory_id = m.id AND e.version = m.version AND e.model = p_model
      WHERE query IS NULL OR strpos(lower(m.content), lower(query)) > 0 OR extensions.word_similarity(query, m.content) >= 0.32
    ), candidates AS (
      SELECT id, kind, scope, project_id, version, left(content, 180) AS excerpt, created_at, archived, verification, distance
      FROM matches WHERE p_model IS NULL OR distance <= 0.27
      ORDER BY distance NULLS LAST, created_at DESC, id OFFSET greatest(coalesce(p_offset, 0), 0) LIMIT 21
    ), recent_events AS (
      SELECT e.memory_id, e.version, e.operation, e.agent_id AS actor_id, e.actor_type, e.created_at
      FROM aevum_private.memory_events AS e
      LEFT JOIN aevum_private.memories AS m ON m.id = e.memory_id
      LEFT JOIN aevum_private.memory_erasures AS d ON d.memory_id = e.memory_id
      WHERE coalesce(m.workspace_id, d.workspace_id) = p_workspace
        AND coalesce(m.scope, d.scope) <> 'private'
        AND (p_project IS NULL OR coalesce(m.project_id, d.project_id) = p_project)
      ORDER BY e.created_at DESC, e.version DESC, e.operation ASC, e.memory_id LIMIT 20
    )
    SELECT jsonb_build_object('items', (SELECT coalesce(jsonb_agg(to_jsonb(c) - 'distance' ORDER BY distance NULLS LAST, created_at DESC, id), '[]'::jsonb)
      FROM (SELECT * FROM candidates LIMIT 20) AS c),
      'has_more', (SELECT count(*) > 20 FROM candidates),
      'audit', (SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY created_at DESC, version DESC, operation ASC, memory_id), '[]'::jsonb) FROM recent_events AS e))
  );
END;
$$;

CREATE FUNCTION public.aevum_review_memory(p_workspace uuid, p_id uuid, p_version integer)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object('memory', aevum_private.memory_view(m.id, p_version), 'latest_version', latest.version,
    'history', (SELECT coalesce(jsonb_agg(to_jsonb(h) ORDER BY version DESC), '[]'::jsonb) FROM (
      SELECT version, author_type, authored_by, verification, archived, created_at
      FROM aevum_private.memory_revisions WHERE memory_id = m.id
      ORDER BY version DESC LIMIT 20
    ) AS h))
  FROM aevum_private.memories AS m
  CROSS JOIN LATERAL (SELECT version, expires_at FROM aevum_private.memory_revisions WHERE memory_id = m.id ORDER BY version DESC LIMIT 1) AS latest
  WHERE m.id = p_id AND m.workspace_id = p_workspace AND m.scope <> 'private'
    AND aevum_private.can_review_memory(p_workspace)
    AND (latest.expires_at IS NULL OR latest.expires_at > now());
$$;

CREATE FUNCTION public.aevum_review_memory_write(p_workspace uuid, p_id uuid, p_version integer, p_key uuid, p_action text,
  p_content text, p_source text, p_verification text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  actor uuid := auth.uid();
  target aevum_private.memories;
  latest aevum_private.memory_revisions;
  previous aevum_private.memory_revisions;
  input_hash bytea := sha256(convert_to(jsonb_build_array(p_version, p_action, p_content, p_source, p_verification)::text, 'UTF8'));
BEGIN
  IF NOT aevum_private.can_review_memory(p_workspace) THEN RETURN NULL; END IF;
  IF p_key IS NULL OR p_version IS NULL OR p_version < 1 OR p_action IS NULL OR p_action NOT IN ('correct', 'archive', 'forget') THEN
    RAISE SQLSTATE '22023';
  END IF;
  IF p_action = 'correct' AND (nullif(btrim(p_content), '') IS NULL OR nullif(btrim(p_source), '') IS NULL
      OR p_verification IS NULL OR p_verification NOT IN ('verified', 'reported', 'inferred', 'hypothesis')
      OR concat_ws(' ', p_content, p_source) ~* '(wb_[0-9a-f-]{36}_[0-9a-f]{64}|-----BEGIN [A-Z ]*PRIVATE KEY-----)') THEN
    RAISE SQLSTATE '22023';
  END IF;
  IF p_action = 'forget' THEN
    -- Use the same key-before-memory lock order as store retries to prevent resurrection.
    PERFORM FROM public.agent_keys AS a
    WHERE a.id = (SELECT owner_agent_id FROM aevum_private.memories
      WHERE id = p_id AND workspace_id = p_workspace AND scope <> 'private')
    FOR UPDATE;
  END IF;
  SELECT m.* INTO target FROM aevum_private.memories AS m
  WHERE m.id = p_id AND m.workspace_id = p_workspace AND m.scope <> 'private' FOR UPDATE;
  IF NOT FOUND THEN
    IF p_action = 'forget' AND EXISTS (SELECT FROM aevum_private.memory_erasures AS e
      WHERE e.memory_id = p_id AND e.workspace_id = p_workspace AND e.erased_by_human = actor
      AND e.erase_key = p_key AND e.erased_version = p_version) THEN
      RETURN jsonb_build_object('id', p_id, 'forgotten', true);
    END IF;
    RETURN NULL;
  END IF;
  SELECT * INTO STRICT latest FROM aevum_private.memory_revisions WHERE memory_id = target.id ORDER BY version DESC LIMIT 1;
  IF p_action <> 'forget' THEN
    IF latest.expires_at IS NOT NULL AND latest.expires_at <= now() THEN RETURN NULL; END IF;
    SELECT * INTO previous FROM aevum_private.memory_revisions WHERE memory_id = target.id AND idempotency_key = p_key;
    IF FOUND THEN
      IF previous.author_type <> 'human' OR previous.authored_by <> actor OR previous.request_hash <> input_hash THEN RAISE SQLSTATE 'AE001'; END IF;
      RETURN aevum_private.memory_view(p_id, previous.version);
    END IF;
  END IF;
  IF latest.version <> p_version THEN RAISE SQLSTATE 'AE002'; END IF;
  IF p_action = 'forget' THEN
    INSERT INTO aevum_private.memory_erasures(memory_id, workspace_id, project_id, owner_agent_id, scope, original_key,
      erase_key, erased_version, erased_by_human) VALUES
      (p_id, p_workspace, target.project_id, target.owner_agent_id, target.scope, target.idempotency_key, p_key, p_version, actor);
    INSERT INTO aevum_private.memory_events(memory_id, version, operation, agent_id, actor_type)
    VALUES (p_id, p_version, 'forgotten', actor, 'human');
    DELETE FROM aevum_private.memories WHERE id = p_id;
    RETURN jsonb_build_object('id', p_id, 'forgotten', true);
  END IF;
  INSERT INTO aevum_private.memory_revisions(memory_id, version, authored_by, author_type, content, source, verification,
    archived, expires_at, idempotency_key, request_hash)
  VALUES (p_id, p_version + 1, actor, 'human', CASE WHEN p_action = 'correct' THEN btrim(p_content) ELSE latest.content END,
    CASE WHEN p_action = 'correct' THEN btrim(p_source) ELSE latest.source END,
    CASE WHEN p_action = 'correct' THEN p_verification ELSE latest.verification END,
    p_action = 'archive' OR latest.archived, latest.expires_at, p_key, input_hash);
  INSERT INTO aevum_private.memory_events(memory_id, version, operation, agent_id, actor_type)
  VALUES (p_id, p_version + 1, 'revised', actor, 'human');
  RETURN aevum_private.memory_view(p_id, p_version + 1);
END;
$$;

REVOKE ALL ON FUNCTION public.aevum_review_memory_list(uuid, uuid, text, integer, text, jsonb),
  public.aevum_review_memory(uuid, uuid, integer), public.aevum_review_memory_write(uuid, uuid, integer, uuid, text, text, text, text)
FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.aevum_review_memory_list(uuid, uuid, text, integer, text, jsonb),
  public.aevum_review_memory(uuid, uuid, integer), public.aevum_review_memory_write(uuid, uuid, integer, uuid, text, text, text, text)
TO authenticated;

NOTIFY pgrst, 'reload schema';
