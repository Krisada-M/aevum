DO $$
<<memory_initial_store>>
DECLARE
  owner_id uuid := gen_random_uuid();
  other_owner_id uuid := gen_random_uuid();
  ws uuid;
  other_ws uuid;
  project uuid := gen_random_uuid();
  hidden_project uuid := gen_random_uuid();
  writer uuid := gen_random_uuid();
  reader uuid := gen_random_uuid();
  foreign_reader uuid := gen_random_uuid();
  department_reader uuid := gen_random_uuid();
  dept uuid := gen_random_uuid();
  input jsonb;
  stored jsonb;
  private_memory jsonb;
  edited jsonb;
  edit_intent jsonb;
  delete_intent jsonb;
  erased jsonb;
  replayed jsonb;
BEGIN
  IF to_regprocedure('public.aevum_memory_store(uuid,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'Memory store authorization surface is absent';
  END IF;
  IF to_regprocedure('public.aevum_memory_update(uuid,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'Memory revision authorization surface is absent';
  END IF;
  IF EXISTS (
    SELECT FROM (VALUES ('aevum_memory_store(uuid,jsonb)'), ('aevum_memory_get(uuid,uuid,integer)'),
      ('aevum_memory_list(uuid,uuid,uuid,integer)'), ('aevum_memory_update(uuid,jsonb)'),
      ('aevum_memory_forget(uuid,jsonb)'), ('aevum_memory_search(uuid,jsonb)'), ('aevum_memory_index(uuid,jsonb)'),
      ('aevum_context_load(uuid,uuid)')) AS rpc(signature)
    WHERE has_function_privilege('anon', 'public.' || rpc.signature, 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.' || rpc.signature, 'EXECUTE')
       OR has_function_privilege('service_role', 'public.' || rpc.signature, 'EXECUTE')
  ) OR has_schema_privilege('service_role', 'aevum_private', 'USAGE') THEN
    RAISE EXCEPTION 'Memory RPC credentials can expose the storage boundary directly';
  END IF;

  INSERT INTO auth.users (id, email) VALUES
    (owner_id, owner_id || '@example.invalid'), (other_owner_id, other_owner_id || '@example.invalid');
  SELECT id INTO STRICT ws FROM public.workspaces WHERE public.workspaces.owner_id = memory_initial_store.owner_id;
  SELECT id INTO STRICT other_ws FROM public.workspaces WHERE public.workspaces.owner_id = other_owner_id;
  INSERT INTO public.projects (id, name, slug, workspace_id) VALUES
    (project, 'Test project', project::text, ws), (hidden_project, 'Other test project', hidden_project::text, ws);
  INSERT INTO public.departments (id, name, slug, workspace_id) VALUES (dept, 'Test department', dept::text, ws);
  INSERT INTO public.agent_keys (id, name, role, key_hash, key_prefix, is_active, created_by, workspace_id) VALUES
    (writer, 'Writer', 'worker', repeat('1', 64), '11111111', true, owner_id::text, ws),
    (reader, 'Reader', 'worker', repeat('2', 64), '22222222', true, owner_id::text, ws),
    (foreign_reader, 'Other workspace', 'worker', repeat('3', 64), '33333333', true, other_owner_id::text, other_ws),
    (department_reader, 'Department scope', 'worker', repeat('4', 64), '44444444', true, owner_id::text, ws);
  INSERT INTO public.agent_permissions (agent_key_id, project_id, department_id, workspace_id, can_read, can_create) VALUES
    (writer, project, NULL, ws, true, true), (reader, project, NULL, ws, true, false),
    (department_reader, project, dept, ws, true, false);

  input := jsonb_build_object('scope', 'project', 'project_id', project, 'kind', 'decision',
    'content', 'Synthetic persisted decision', 'verification', 'verified', 'source', 'Synthetic test evidence',
    'idempotency_key', gen_random_uuid());
  stored := public.aevum_memory_store(writer, input);
  IF stored->>'content' IS DISTINCT FROM 'Synthetic persisted decision'
      OR stored->>'version' IS DISTINCT FROM '1'
      OR public.aevum_memory_store(writer, input) IS DISTINCT FROM stored THEN
    RAISE EXCEPTION 'First revision or idempotent retry was not preserved';
  END IF;
  BEGIN
    PERFORM public.aevum_memory_store(writer, input || '{"content":"Different intent"}'::jsonb);
    RAISE EXCEPTION 'A retry with changed content was accepted';
  EXCEPTION WHEN SQLSTATE 'AE001' THEN NULL;
  END;
  IF public.aevum_memory_store(reader, input) IS NOT NULL
      OR public.aevum_memory_store(writer, input || jsonb_build_object('project_id', hidden_project)) IS NOT NULL
      OR public.aevum_memory_get(reader, (stored->>'id')::uuid) IS DISTINCT FROM stored
      OR public.aevum_memory_get(foreign_reader, (stored->>'id')::uuid) IS NOT NULL
      OR public.aevum_memory_get(department_reader, (stored->>'id')::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'Memory read/write scope was not enforced';
  END IF;
  private_memory := public.aevum_memory_store(writer, input || jsonb_build_object('scope', 'private', 'idempotency_key', gen_random_uuid()));
  IF private_memory->>'scope' IS DISTINCT FROM 'private'
      OR public.aevum_memory_get(reader, (private_memory->>'id')::uuid) IS NOT NULL
      OR jsonb_array_length(public.aevum_memory_list(reader, NULL, NULL, 10)->'items') IS DISTINCT FROM 1
      OR jsonb_array_length(public.aevum_memory_list(foreign_reader, NULL, NULL, 10)->'items') IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'Listing or reading escaped authorized scope';
  END IF;

  edit_intent := jsonb_build_object('id', stored->>'id', 'expected_version', 1,
    'content', 'Synthetic revised decision', 'source', 'Revision evidence',
    'verification', 'reported', 'idempotency_key', gen_random_uuid(), 'archived', true);
  IF public.aevum_memory_update(reader, edit_intent) IS NOT NULL THEN
    RAISE EXCEPTION 'Read-only credentials changed a memory';
  END IF;
  edited := public.aevum_memory_update(writer, edit_intent);
  IF edited->>'version' IS DISTINCT FROM '2' OR edited->>'archived' IS DISTINCT FROM 'true'
      OR public.aevum_memory_update(writer, edit_intent) IS DISTINCT FROM edited
      OR public.aevum_memory_get(writer, (stored->>'id')::uuid, 1)->>'content' IS DISTINCT FROM stored->>'content'
      OR public.aevum_memory_store(writer, input) IS DISTINCT FROM stored
      OR jsonb_array_length(public.aevum_memory_list(reader, NULL, NULL, 10)->'items') IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'Revision history, archive state, listing, or replay changed';
  END IF;
  BEGIN
    PERFORM public.aevum_memory_update(writer, edit_intent || jsonb_build_object('idempotency_key', gen_random_uuid()));
    RAISE EXCEPTION 'Stale revision changed a memory';
  EXCEPTION WHEN SQLSTATE 'AE002' THEN NULL;
  END;
  delete_intent := jsonb_build_object('id', private_memory->>'id', 'expected_version', 1, 'idempotency_key', gen_random_uuid());
  IF public.aevum_memory_forget(reader, delete_intent) IS NOT NULL THEN
    RAISE EXCEPTION 'Read-only credentials deleted private memory';
  END IF;
  erased := public.aevum_memory_forget(writer, delete_intent);
  replayed := public.aevum_memory_forget(writer, delete_intent);
  IF erased->>'forgotten' IS DISTINCT FROM 'true'
      OR replayed IS DISTINCT FROM erased
      OR public.aevum_memory_get(writer, (private_memory->>'id')::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'Permanent delete did not erase memory or support retry';
  END IF;
  IF EXISTS (SELECT FROM aevum_private.memory_revisions AS r WHERE r.memory_id = (private_memory->>'id')::uuid)
      OR NOT EXISTS (SELECT FROM aevum_private.memory_events AS e WHERE e.memory_id = (stored->>'id')::uuid
        AND e.operation = 'revised' AND e.version = 2 AND e.agent_id = writer) THEN
    RAISE EXCEPTION 'Derived history survived deletion or the revision audit did not commit';
  END IF;

  UPDATE public.agent_keys SET is_active = false WHERE id = writer;
  IF public.aevum_memory_get(writer, (stored->>'id')::uuid) IS NOT NULL
      OR public.aevum_memory_store(writer, input) IS NOT NULL THEN
    RAISE EXCEPTION 'Revoked identity was allowed to read or replay';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
