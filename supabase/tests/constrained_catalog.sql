DO $$
DECLARE
  tenant_owner uuid := gen_random_uuid();
  other_owner uuid := gen_random_uuid();
  ws uuid;
  other_ws uuid;
  actor uuid := gen_random_uuid();
  worker uuid := gen_random_uuid();
  foreign_manager uuid := gen_random_uuid();
  secret text := repeat('a',64);
  worker_secret text := repeat('b',64);
  foreign_secret text := repeat('c',64);
  foreign_project uuid := gen_random_uuid();
  project jsonb;
  second jsonb;
  renamed jsonb;
  department jsonb;
  archived jsonb;
  bad record;
BEGIN
  INSERT INTO auth.users(id,email) VALUES (tenant_owner,tenant_owner || '@example.invalid'),
    (other_owner,other_owner || '@example.invalid');
  SELECT w.id INTO STRICT ws FROM public.workspaces AS w WHERE w.owner_id=tenant_owner;
  SELECT w.id INTO STRICT other_ws FROM public.workspaces AS w WHERE w.owner_id=other_owner;
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by) VALUES
    (actor,'Catalog manager','manager',encode(sha256(convert_to(secret,'UTF8')),'hex'),'aaaaaaaa',ws,tenant_owner),
    (worker,'Catalog worker','worker',encode(sha256(convert_to(worker_secret,'UTF8')),'hex'),'bbbbbbbb',ws,tenant_owner),
    (foreign_manager,'Foreign manager','manager',encode(sha256(convert_to(foreign_secret,'UTF8')),'hex'),'cccccccc',other_ws,other_owner);
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES (foreign_project,'Foreign catalog','foreign-catalog',other_ws);

  SET LOCAL ROLE aevum_task_reader;
  IF to_regprocedure('aevum_task_rpc.manage_catalog(uuid,text,text,text,uuid,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'Constrained catalog RPC is absent';
  END IF;

  BEGIN
    PERFORM aevum_task_rpc.manage_catalog(worker,worker_secret,'project','create',NULL,
      jsonb_build_object('name','Worker project','slug','worker-project'));
    RAISE EXCEPTION 'Worker created a project';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_catalog(actor,repeat('d',64),'project','create',NULL,
      jsonb_build_object('name','Wrong secret','slug','wrong-secret'));
    RAISE EXCEPTION 'Catalog accepted the wrong agent secret';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  project := aevum_task_rpc.manage_catalog(actor,secret,'project','create',NULL,
    jsonb_build_object('name','  Catalog One  ','slug','catalog-one'));
  IF project->>'name' <> 'Catalog One' OR project->>'slug' <> 'catalog-one'
    OR (project->>'workspace_id')::uuid <> ws OR (project->>'is_archived')::boolean THEN
    RAISE EXCEPTION 'Created project did not preserve the trimmed name, slug, and tenant';
  END IF;
  BEGIN
    PERFORM aevum_task_rpc.manage_catalog(actor,secret,'project','create',NULL,
      jsonb_build_object('name','Catalog One','slug','catalog-one-b'));
    RAISE EXCEPTION 'Duplicate project name was accepted';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'catalog_name_exists' THEN RAISE; END IF;
  END;
  second := aevum_task_rpc.manage_catalog(actor,secret,'project','create',NULL,
    jsonb_build_object('name','Catalog   One!','slug','catalog-one'));
  IF second->>'slug' <> 'catalog-one-2' THEN RAISE EXCEPTION 'Slug collision did not receive a suffix'; END IF;

  -- The same slug is available in another workspace without suffixing.
  IF aevum_task_rpc.manage_catalog(foreign_manager,foreign_secret,'project','create',NULL,
    jsonb_build_object('name','Catalog One','slug','catalog-one'))->>'slug' <> 'catalog-one' THEN
    RAISE EXCEPTION 'Slug allocation leaked across workspaces';
  END IF;

  BEGIN
    PERFORM aevum_task_rpc.manage_catalog(actor,secret,'project','rename',foreign_project,
      jsonb_build_object('name','Stolen','slug','stolen'));
    RAISE EXCEPTION 'Manager renamed a foreign workspace project';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'catalog_not_found' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_catalog(actor,secret,'project','archive',foreign_project,'{}'::jsonb);
    RAISE EXCEPTION 'Manager archived a foreign workspace project';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'catalog_not_found' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_catalog(actor,secret,'project','rename',(second->>'id')::uuid,
      jsonb_build_object('name','Catalog One','slug','catalog-one'));
    RAISE EXCEPTION 'Rename to an existing name was accepted';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'catalog_name_exists' THEN RAISE; END IF;
  END;

  renamed := aevum_task_rpc.manage_catalog(actor,secret,'project','rename',(second->>'id')::uuid,
    jsonb_build_object('name','Catalog Two','slug','catalog-two'));
  IF renamed->>'name' <> 'Catalog Two' OR renamed->>'slug' <> 'catalog-two' THEN
    RAISE EXCEPTION 'Rename did not persist';
  END IF;
  -- Keeping the existing name and slug is not a conflict with the row itself.
  IF aevum_task_rpc.manage_catalog(actor,secret,'project','rename',(second->>'id')::uuid,
    jsonb_build_object('name','Catalog Two','slug','catalog-two'))->>'slug' <> 'catalog-two' THEN
    RAISE EXCEPTION 'Idempotent rename conflicted with itself';
  END IF;

  archived := aevum_task_rpc.manage_catalog(actor,secret,'project','archive',(second->>'id')::uuid,'{}'::jsonb);
  IF (archived->>'is_archived')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Archive did not persist'; END IF;

  department := aevum_task_rpc.manage_catalog(actor,secret,'department','create',NULL,
    jsonb_build_object('name','Platform','slug','platform'));
  BEGIN
    PERFORM aevum_task_rpc.manage_catalog(actor,secret,'department','rename',(project->>'id')::uuid,
      jsonb_build_object('name','Wrong table','slug','wrong-table'));
    RAISE EXCEPTION 'Department rename reached a project row';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'catalog_not_found' THEN RAISE; END IF;
  END;

  FOR bad IN SELECT * FROM (VALUES
    ('widget','create',NULL::uuid,'{"name":"x","slug":"x"}'::jsonb),
    ('project','delete',NULL::uuid,'{"name":"x","slug":"x"}'::jsonb),
    ('project','create',NULL::uuid,'{"name":"   ","slug":"x"}'::jsonb),
    ('project','create',NULL::uuid,'{"name":"x","slug":"Not A Slug"}'::jsonb),
    ('project','create',NULL::uuid,'{"name":"x","slug":"x","workspace_id":"other"}'::jsonb),
    ('project','create',(project->>'id')::uuid,'{"name":"x","slug":"x"}'::jsonb),
    ('project','rename',NULL::uuid,'{"name":"x","slug":"x"}'::jsonb),
    ('project','archive',(project->>'id')::uuid,'{"name":"x"}'::jsonb)
  ) AS v(kind,action,target,fields) LOOP
    BEGIN
      PERFORM aevum_task_rpc.manage_catalog(actor,secret,bad.kind,bad.action,bad.target,bad.fields);
      RAISE EXCEPTION 'Malformed catalog request % % was accepted', bad.kind, bad.action;
    EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
    END;
  END LOOP;

  RESET ROLE;
  IF NOT EXISTS (SELECT FROM public.departments AS d WHERE d.id=(department->>'id')::uuid AND d.workspace_id=ws) THEN
    RAISE EXCEPTION 'Department was not created in the actor workspace';
  END IF;
  IF (SELECT count(*) FROM public.projects AS p WHERE p.workspace_id=ws) <> 2
    OR EXISTS (SELECT FROM public.projects AS p WHERE p.workspace_id=ws AND p.name IN ('Stolen','Wrong secret','Worker project'))
    OR (SELECT is_archived FROM public.projects WHERE id=foreign_project) THEN
    RAISE EXCEPTION 'A denied catalog request changed project rows';
  END IF;
  IF (SELECT array_agg(e.event_type ORDER BY e.created_at,e.event_type) FROM public.event_log AS e
      WHERE e.workspace_id=ws AND e.actor_id=actor::text AND e.target_type='project')
    IS DISTINCT FROM ARRAY['project_archived','project_created','project_created','project_renamed','project_renamed']::text[] THEN
    RAISE EXCEPTION 'Project catalog audit events were not recorded exactly once per mutation';
  END IF;
  IF NOT EXISTS (SELECT FROM public.event_log AS e WHERE e.target_id=(second->>'id')::uuid AND e.event_type='project_renamed'
      AND e.old_value->>'slug'='catalog-one-2' AND e.new_value->>'slug'='catalog-two')
    OR NOT EXISTS (SELECT FROM public.event_log AS e WHERE e.target_id=(department->>'id')::uuid
      AND e.event_type='department_created' AND e.target_type='department' AND e.source='mcp') THEN
    RAISE EXCEPTION 'Catalog audit payload did not preserve old and new values';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END
$$;
