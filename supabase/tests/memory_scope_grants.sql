DO $$
DECLARE
  owner uuid := gen_random_uuid();
  outsider uuid := gen_random_uuid();
  ws uuid;
  foreign_ws uuid;
  source_project uuid := gen_random_uuid();
  target_project uuid := gen_random_uuid();
  foreign_project uuid := gen_random_uuid();
  author uuid := gen_random_uuid();
  recipient uuid := gen_random_uuid();
  workspace_memory jsonb;
  cross_memory jsonb;
  granted boolean;
BEGIN
  IF to_regprocedure('public.aevum_set_workspace_memory_grant(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'Explicit memory scope grants are absent';
  END IF;
  INSERT INTO auth.users(id,email) VALUES (owner,owner || '@example.invalid'), (outsider,outsider || '@example.invalid');
  SELECT id INTO STRICT ws FROM public.workspaces WHERE owner_id = owner;
  SELECT id INTO STRICT foreign_ws FROM public.workspaces WHERE owner_id = outsider;
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES (source_project,'Source',source_project::text,ws),
    (target_project,'Target',target_project::text,ws), (foreign_project,'Foreign',foreign_project::text,foreign_ws);
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by,is_active) VALUES
    (author,'Author','worker',repeat('1',64),'11111111',ws,owner,true),
    (recipient,'Recipient','worker',repeat('2',64),'22222222',ws,owner,true);
  INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create) VALUES
    (author,source_project,ws,true,true), (recipient,target_project,ws,true,false);

  PERFORM set_config('request.jwt.claim.sub', outsider::text, true);
  SET LOCAL ROLE authenticated;
  granted := public.aevum_set_workspace_memory_grant(author,'write');
  IF granted IS DISTINCT FROM false THEN RAISE EXCEPTION 'Non-owner can grant workspace memory'; END IF;
  PERFORM set_config('request.jwt.claim.sub', owner::text, true);
  granted := public.aevum_set_cross_project_memory_grant(source_project,foreign_project,true);
  IF granted IS DISTINCT FROM false THEN RAISE EXCEPTION 'Cross-workspace share was accepted'; END IF;
  granted := public.aevum_set_workspace_memory_grant(author,'write');
  IF granted IS DISTINCT FROM true THEN RAISE EXCEPTION 'Workspace owner could not grant write'; END IF;

  RESET ROLE;
  workspace_memory := public.aevum_memory_store(author,jsonb_build_object('scope','workspace','kind','lesson',
    'content','Allowed workspace lesson','source','Test','verification','reported','idempotency_key',gen_random_uuid()));
  cross_memory := public.aevum_memory_store(author,jsonb_build_object('scope','cross_project','project_id',source_project,'kind','lesson',
    'content','Directed project lesson','source','Test','verification','reported','idempotency_key',gen_random_uuid()));
  IF workspace_memory IS NULL OR cross_memory IS NULL OR public.aevum_memory_get(recipient,(workspace_memory->>'id')::uuid) IS NOT NULL
      OR public.aevum_memory_get(recipient,(cross_memory->>'id')::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'New scopes are not deny by default';
  END IF;

  SET LOCAL ROLE authenticated;
  granted := public.aevum_set_workspace_memory_grant(recipient,'read');
  IF granted IS DISTINCT FROM true THEN RAISE EXCEPTION 'Workspace grant failed'; END IF;
  granted := public.aevum_set_cross_project_memory_grant(source_project,target_project,true);
  IF granted IS DISTINCT FROM true THEN RAISE EXCEPTION 'Directed sharing grant failed'; END IF;

  RESET ROLE;
  IF public.aevum_memory_get(recipient,(workspace_memory->>'id')::uuid) IS NULL
      OR public.aevum_memory_get(recipient,(cross_memory->>'id')::uuid) IS NULL
      OR public.aevum_memory_search(recipient,'{"query":"Directed project lesson"}')->'items'->0->>'id' IS DISTINCT FROM cross_memory->>'id' THEN
    RAISE EXCEPTION 'Share was not visible through both authorized paths';
  END IF;
  SET LOCAL ROLE authenticated;
  PERFORM public.aevum_set_cross_project_memory_grant(source_project,target_project,false);
  PERFORM public.aevum_set_workspace_memory_grant(recipient,NULL);
  RESET ROLE;
  IF public.aevum_memory_get(recipient,(workspace_memory->>'id')::uuid) IS NOT NULL
      OR public.aevum_memory_get(recipient,(cross_memory->>'id')::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'Revoked scope persisted';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
