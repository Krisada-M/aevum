DO $$
DECLARE
  tenant_owner uuid := gen_random_uuid();
  ws uuid;
  allowed_project uuid := gen_random_uuid();
  hidden_project uuid := gen_random_uuid();
  agent uuid := gen_random_uuid();
  other_agent uuid := gen_random_uuid();
  decision jsonb;
  handoff jsonb;
  checkpoint jsonb;
  hidden_memory jsonb;
  response jsonb;
BEGIN
  IF to_regprocedure('public.aevum_memory_search(uuid,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'Memory retrieval surface is absent';
  END IF;
  INSERT INTO auth.users(id, email) VALUES (tenant_owner, tenant_owner || '@example.invalid');
  SELECT id INTO STRICT ws FROM public.workspaces WHERE owner_id = tenant_owner;
  INSERT INTO public.projects(id, name, slug, workspace_id) VALUES
    (allowed_project, 'Visible project', allowed_project::text, ws), (hidden_project, 'Hidden project', hidden_project::text, ws);
  INSERT INTO public.tasks(project_id, description, status, created_by_type, created_by_id, updated_by_type, updated_by_id, source, workspace_id)
  VALUES (allowed_project, 'Synthetic blocked migration', 'blocked', 'human', tenant_owner, 'human', tenant_owner, 'ui', ws),
    (hidden_project, 'Synthetic hidden task', 'todo', 'human', tenant_owner, 'human', tenant_owner, 'ui', ws);
  INSERT INTO public.agent_keys (id, name, role, key_hash, key_prefix, is_active, created_by, workspace_id) VALUES
    (agent, 'Reader', 'worker', repeat('1', 64), '11111111', true, tenant_owner, ws),
    (other_agent, 'Other project', 'worker', repeat('2', 64), '22222222', true, tenant_owner, ws);
  INSERT INTO public.agent_permissions (agent_key_id, project_id, workspace_id, can_read, can_create) VALUES
    (agent, allowed_project, ws, true, true), (other_agent, hidden_project, ws, true, true);

  decision := public.aevum_memory_store(agent, jsonb_build_object('scope', 'project', 'project_id', allowed_project,
    'kind', 'decision', 'content', 'ขั้นตอนกู้คืนข้อมูลสำรองบน staging', 'source', 'Scenario', 'verification', 'verified', 'idempotency_key', gen_random_uuid()));
  handoff := public.aevum_memory_store(agent, jsonb_build_object('scope', 'project', 'project_id', allowed_project,
    'kind', 'handoff', 'content', 'Follow the backup review', 'source', 'Scenario', 'verification', 'reported', 'idempotency_key', gen_random_uuid()));
  checkpoint := public.aevum_memory_store(agent, jsonb_build_object('scope', 'project', 'project_id', allowed_project,
    'kind', 'checkpoint', 'content', 'Staged schema before failing restore', 'source', 'Scenario', 'verification', 'reported', 'idempotency_key', gen_random_uuid()));
  hidden_memory := public.aevum_memory_store(other_agent, jsonb_build_object('scope', 'project', 'project_id', hidden_project,
    'kind', 'decision', 'content', 'ขั้นตอนกู้คืนข้อมูลสำรองบน staging', 'source', 'Hidden project', 'verification', 'verified', 'idempotency_key', gen_random_uuid()));
  response := public.aevum_memory_search(agent, jsonb_build_object('query', 'กู้คืนข้อมูลสำรอง'));
  IF jsonb_array_length(response->'items') IS DISTINCT FROM 1 OR response->'items'->0->>'id' IS DISTINCT FROM decision->>'id' THEN
    RAISE EXCEPTION 'Thai exact substring or authorized search result is incorrect';
  END IF;
  PERFORM public.aevum_memory_index(agent, jsonb_build_object('id', decision->>'id', 'version', 1,
    'embedding_model', 'synthetic:test', 'embedding', '[1,0,0]'::jsonb));
  PERFORM public.aevum_memory_index(other_agent, jsonb_build_object('id', hidden_memory->>'id', 'version', 1,
    'embedding_model', 'synthetic:test', 'embedding', '[1,0,0]'::jsonb));
  response := public.aevum_memory_search(agent, jsonb_build_object('query', 'zirconium', 'embedding_model', 'synthetic:test',
    'embedding', '[1,0,0]'::jsonb));
  IF jsonb_array_length(response->'items') IS DISTINCT FROM 1
      OR response->'items'->0->>'id' IS DISTINCT FROM decision->>'id' THEN
    RAISE EXCEPTION 'Similarity search missed the allowed revision or returned the hidden one';
  END IF;
  response := public.aevum_context_load(agent, allowed_project);
  IF response->'project'->>'id' IS DISTINCT FROM allowed_project::text
      OR response->'tasks'->0->>'description' IS DISTINCT FROM 'Synthetic blocked migration'
      OR response->'checkpoint'->>'id' IS DISTINCT FROM checkpoint->>'id'
      OR response->'handoff'->>'id' IS DISTINCT FROM handoff->>'id'
      OR response->'memories'->0->>'id' IS DISTINCT FROM decision->>'id'
      OR public.aevum_context_load(agent, hidden_project) IS NOT NULL THEN
    RAISE EXCEPTION 'Context missed allowed evidence or exposed another project';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
