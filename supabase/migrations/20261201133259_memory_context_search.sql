CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;

ALTER TABLE aevum_private.memories DROP CONSTRAINT memories_kind_check;
ALTER TABLE aevum_private.memories ADD CHECK (kind IN
  ('semantic', 'episodic', 'procedural', 'decision', 'lesson', 'preference', 'handoff', 'evidence', 'checkpoint'));

CREATE TABLE aevum_private.memory_embeddings (
  memory_id uuid NOT NULL,
  version integer NOT NULL,
  model text NOT NULL CHECK (model ~ '^[a-zA-Z0-9._/@:-]{1,128}$'),
  embedding extensions.vector NOT NULL CHECK (extensions.vector_dims(embedding) BETWEEN 1 AND 4096),
  PRIMARY KEY (memory_id, version, model),
  FOREIGN KEY (memory_id, version) REFERENCES aevum_private.memory_revisions(memory_id, version) ON DELETE CASCADE
);
ALTER TABLE aevum_private.memory_embeddings ENABLE ROW LEVEL SECURITY;

-- Operators consume the vector only after the authorized candidate set has materialized.
CREATE FUNCTION public.aevum_memory_search(p_agent_id uuid, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  query text := trim(p_input->>'query');
  model_id text := p_input->>'embedding_model';
  query_vector extensions.vector;
  result_limit integer := least(greatest(coalesce((p_input->>'limit')::integer, 5), 1), 10);
BEGIN
  IF query IS NULL OR query = '' OR octet_length(query) > 1024 THEN RAISE SQLSTATE '22023'; END IF;
  IF (model_id IS NULL) <> (p_input->>'embedding' IS NULL) THEN RAISE SQLSTATE '22023'; END IF;
  IF model_id IS NOT NULL THEN
    query_vector := (p_input->>'embedding')::extensions.vector;
    IF model_id !~ '^[a-zA-Z0-9._/@:-]{1,128}$' OR extensions.vector_dims(query_vector) > 4096
       OR extensions.vector_norm(query_vector) = 0 THEN RAISE SQLSTATE '22023'; END IF;
  END IF;

  RETURN (
    WITH visible AS MATERIALIZED (
      SELECT m.id, r.version, r.content, r.created_at
      FROM aevum_private.memories AS m
      CROSS JOIN LATERAL (SELECT rev.* FROM aevum_private.memory_revisions AS rev WHERE rev.memory_id = m.id ORDER BY version DESC LIMIT 1) AS r
      WHERE m.workspace_id = (SELECT a.workspace_id FROM public.agent_keys AS a WHERE a.id = p_agent_id AND a.is_active)
        AND (p_input->>'project_id' IS NULL OR m.project_id = (p_input->>'project_id')::uuid)
        AND (p_input->>'kind' IS NULL OR m.kind = p_input->>'kind')
        AND (p_input->>'verification' IS NULL OR r.verification = p_input->>'verification')
        AND (p_input->>'updated_after' IS NULL OR r.created_at > (p_input->>'updated_after')::timestamptz)
        AND NOT r.archived AND (r.expires_at IS NULL OR r.expires_at > now())
        AND aevum_private.can_access_memory(p_agent_id, m.workspace_id, m.project_id, m.owner_agent_id, m.scope, false)
    ), lexical_scores AS (
      SELECT id, CASE WHEN strpos(lower(content), lower(query)) > 0 THEN 2.0
        ELSE extensions.word_similarity(query, content) END AS score FROM visible
    ), lexical AS (
      SELECT id, row_number() OVER (ORDER BY score DESC, id) AS rank FROM lexical_scores
      WHERE score >= 0.32 ORDER BY score DESC, id LIMIT 30
    ), vector_scores AS (
      SELECT v.id, CASE WHEN extensions.vector_dims(e.embedding) = extensions.vector_dims(query_vector)
        THEN e.embedding OPERATOR(extensions.<=>) query_vector END AS distance
      FROM visible AS v JOIN aevum_private.memory_embeddings AS e ON e.memory_id = v.id AND e.version = v.version
      WHERE e.model = model_id AND query_vector IS NOT NULL
    ), semantic AS (
      SELECT id, row_number() OVER (ORDER BY distance, id) AS rank FROM vector_scores
      WHERE distance <= 0.27 ORDER BY distance, id LIMIT 30
    ), ranked AS (
      SELECT coalesce(l.id, s.id) AS id, coalesce(1.0 / (60 + l.rank), 0) + coalesce(1.0 / (60 + s.rank), 0) AS score
      FROM lexical AS l FULL JOIN semantic AS s USING (id)
      ORDER BY score DESC, id LIMIT result_limit
    )
    SELECT jsonb_build_object('items', coalesce(jsonb_agg(aevum_private.memory_view(r.id, NULL) ORDER BY r.score DESC, r.id), '[]'::jsonb))
    FROM ranked AS r
  );
END;
$$;

-- Embeddings are replaceable, derived data; key and revision checks happen in the same transaction as the write.
CREATE FUNCTION public.aevum_memory_index(p_agent_id uuid, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_id uuid := (p_input->>'id')::uuid;
  target_version integer := (p_input->>'version')::integer;
  model_id text := p_input->>'embedding_model';
  vec extensions.vector := (p_input->>'embedding')::extensions.vector;
  memory aevum_private.memories;
BEGIN
  IF target_version IS NULL OR target_version < 1 OR model_id IS NULL OR model_id !~ '^[a-zA-Z0-9._/@:-]{1,128}$'
      OR vec IS NULL OR extensions.vector_dims(vec) > 4096 OR extensions.vector_norm(vec) = 0 THEN RAISE SQLSTATE '22023'; END IF;
  PERFORM FROM public.agent_keys WHERE id = p_agent_id AND is_active FOR SHARE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT m.* INTO memory FROM aevum_private.memories AS m WHERE m.id = target_id AND m.owner_agent_id = p_agent_id FOR SHARE;
  IF NOT FOUND OR NOT aevum_private.can_access_memory(p_agent_id, memory.workspace_id, memory.project_id, memory.owner_agent_id, memory.scope, true) THEN
    RETURN NULL;
  END IF;
  IF NOT EXISTS (SELECT FROM aevum_private.memory_revisions WHERE memory_id = target_id AND version = target_version) THEN
    RAISE SQLSTATE 'AE002';
  END IF;
  INSERT INTO aevum_private.memory_embeddings (memory_id, version, model, embedding)
  VALUES (target_id, target_version, model_id, vec)
  ON CONFLICT (memory_id, version, model) DO NOTHING;
  IF NOT FOUND AND NOT EXISTS (SELECT FROM aevum_private.memory_embeddings AS e
      WHERE e.memory_id = target_id AND e.version = target_version AND e.model = model_id AND e.embedding OPERATOR(extensions.=) vec) THEN
    RAISE SQLSTATE 'AE001';
  END IF;
  RETURN jsonb_build_object('id', target_id, 'version', target_version, 'embedding_model', model_id);
END;
$$;

CREATE FUNCTION public.aevum_context_load(p_agent_id uuid, p_project_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  WITH project AS MATERIALIZED (
    SELECT p.id, p.name, p.slug FROM public.projects AS p WHERE p.id = p_project_id
      AND aevum_private.can_access_memory(p_agent_id, p.workspace_id, p.id, p_agent_id, 'project', false)
  ), active_tasks AS (
    SELECT t.id, left(t.description, 512) AS description, t.status, t.version, t.priority
    FROM project AS p JOIN public.tasks AS t ON t.project_id = p.id
    WHERE NOT t.is_archived AND t.status IN ('todo', 'in_progress', 'blocked')
    ORDER BY (t.status = 'blocked') DESC, t.updated_at DESC, t.id LIMIT 8
  ), eligible AS MATERIALIZED (
    SELECT m.id, m.kind, latest.verification, latest.created_at
    FROM project AS p JOIN aevum_private.memories AS m ON m.project_id = p.id
    CROSS JOIN LATERAL (SELECT r.* FROM aevum_private.memory_revisions AS r WHERE r.memory_id = m.id ORDER BY r.version DESC LIMIT 1) AS latest
    WHERE NOT latest.archived AND (latest.expires_at IS NULL OR latest.expires_at > now())
      AND aevum_private.can_access_memory(p_agent_id, m.workspace_id, m.project_id, m.owner_agent_id, m.scope, false)
  ), topical AS (
    SELECT id, created_at FROM eligible WHERE kind = 'decision' OR kind = 'evidence' AND verification = 'verified'
    ORDER BY created_at DESC, id LIMIT 3
  )
  SELECT jsonb_build_object(
    'project', to_jsonb(p),
    'tasks', coalesce((SELECT jsonb_agg(to_jsonb(t)) FROM active_tasks AS t), '[]'::jsonb),
    'checkpoint', aevum_private.memory_view((SELECT id FROM eligible WHERE kind = 'checkpoint' ORDER BY created_at DESC, id LIMIT 1), NULL),
    'handoff', aevum_private.memory_view((SELECT id FROM eligible WHERE kind = 'handoff' ORDER BY created_at DESC, id LIMIT 1), NULL),
    'memories', coalesce((SELECT jsonb_agg(aevum_private.memory_view(id, NULL) ORDER BY created_at DESC, id) FROM topical), '[]'::jsonb)
  ) FROM project AS p;
$$;

REVOKE ALL ON FUNCTION public.aevum_memory_search(uuid, jsonb), public.aevum_memory_index(uuid, jsonb),
  public.aevum_context_load(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.aevum_memory_search(uuid, jsonb), public.aevum_memory_index(uuid, jsonb),
  public.aevum_context_load(uuid, uuid) TO service_role;

NOTIFY pgrst, 'reload schema';
