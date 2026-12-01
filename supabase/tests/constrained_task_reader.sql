DO $$
DECLARE
  tenant_owner uuid := gen_random_uuid();
  outsider uuid := gen_random_uuid();
  ws uuid;
  project uuid := gen_random_uuid();
  foreign_project uuid := gen_random_uuid();
  department uuid := gen_random_uuid();
  key_id uuid := gen_random_uuid();
  secret text := repeat('a', 64);
  row jsonb;
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='aevum_task_reader'
    AND NOT (rolsuper OR rolbypassrls OR rolcreaterole OR rolinherit OR rolcanlogin)) THEN
    RAISE EXCEPTION 'Constrained task reader role is absent or privileged';
  END IF;
  IF to_regprocedure('aevum_task_rpc.agent_context(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'Constrained role cannot authenticate agents';
  END IF;
  IF to_regprocedure('aevum_task_rpc.provenance(uuid,text,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'Constrained role cannot read scoped provenance';
  END IF;
  IF EXISTS (SELECT FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid=p.pronamespace
    WHERE p.prosecdef AND n.nspname NOT IN ('aevum_task_rpc','pg_catalog','information_schema')
      AND has_schema_privilege('aevum_task_reader',n.oid,'USAGE')
      AND has_function_privilege('aevum_task_reader',p.oid,'EXECUTE')) THEN
    RAISE EXCEPTION 'Constrained task reader can call an unrelated privileged function';
  END IF;
  IF NOT has_schema_privilege('authenticated','public','USAGE') THEN RAISE EXCEPTION 'Dashboard role lost public usage'; END IF;
  IF EXISTS (SELECT FROM pg_auth_members AS m JOIN pg_roles AS r ON r.oid=m.member WHERE r.rolname='aevum_task_reader')
    OR pg_has_role('anon','aevum_task_reader','SET')
    OR pg_has_role('authenticated','aevum_task_reader','SET')
    OR pg_has_role('service_role','aevum_task_reader','SET') THEN
    RAISE EXCEPTION 'Database client role memberships are wider than expected';
  END IF;

  INSERT INTO auth.users(id,email) VALUES (tenant_owner,tenant_owner || '@example.invalid'),(outsider,outsider || '@example.invalid');
  SELECT id INTO STRICT ws FROM public.workspaces AS w WHERE w.owner_id=tenant_owner;
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES (project,'Owned project',project::text,ws),
    (foreign_project,'Other workspace',foreign_project::text,(SELECT id FROM public.workspaces AS w WHERE w.owner_id=outsider));
  INSERT INTO public.departments(id,name,slug,workspace_id) VALUES (department,'Assignment department',department::text,ws);
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by)
  VALUES (key_id,'Synthetic key','worker',encode(sha256(convert_to(secret,'UTF8')),'hex'),left(secret,8),ws,tenant_owner);
  INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read) VALUES (key_id,project,ws,true);
  INSERT INTO public.tasks(project_id,workspace_id,description,created_by_type,created_by_id,updated_by_type,updated_by_id,source)
  VALUES (project,ws,'Constrained role task','agent',key_id::text,'agent',key_id::text,'mcp');

  SET LOCAL ROLE aevum_task_reader;
  BEGIN
    PERFORM 1 FROM public.agent_keys;
    RAISE EXCEPTION 'Reader can directly access key storage';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM 1 FROM public.tasks;
    RAISE EXCEPTION 'Reader can bypass the task function';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  row := aevum_task_rpc.agent_context(key_id,secret);
  IF row->>'keyId' IS DISTINCT FROM key_id::text OR row->>'workspaceId' IS DISTINCT FROM ws::text
    OR row->'permissions'->0->>'projectId' IS DISTINCT FROM project::text
    OR row ?| ARRAY['key_hash','keyHash','secret'] THEN
    RAISE EXCEPTION 'Authenticated context is missing its scope or contains credential material';
  END IF;
  IF aevum_task_rpc.agent_context(key_id,repeat('b',64)) IS NOT NULL THEN
    RAISE EXCEPTION 'Incorrect agent credential was accepted';
  END IF;
  IF aevum_task_rpc.auth_failures('192.0.2.37',false) <> 0 THEN
    RAISE EXCEPTION 'Unseen IP unexpectedly has an auth failure';
  END IF;
  IF aevum_task_rpc.auth_failures('192.0.2.37',true) <> 1 THEN
    RAISE EXCEPTION 'First pre-auth failure was not recorded';
  END IF;
  IF aevum_task_rpc.auth_failures('192.0.2.37',false) <> 1 THEN
    RAISE EXCEPTION 'Reading pre-auth failures changed the counter';
  END IF;
  BEGIN
    PERFORM aevum_task_rpc.count_agent_request(key_id,repeat('b',64));
    RAISE EXCEPTION 'Wrong agent key could consume rate limit allowance';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF aevum_task_rpc.count_agent_request(key_id,secret) <> 1 THEN
    RAISE EXCEPTION 'First request was not counted once';
  END IF;
  IF aevum_task_rpc.count_agent_request(key_id,secret) <> 2 THEN
    RAISE EXCEPTION 'Second request was not counted once';
  END IF;
  BEGIN
    PERFORM aevum_task_rpc.provenance(key_id,secret,jsonb_build_object('project_id',project));
    RAISE EXCEPTION 'Worker key could read project audit history';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.list_tasks(key_id,repeat('b',64),jsonb_build_object('project_id',project));
    RAISE EXCEPTION 'Reader accepted the wrong agent secret';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF EXISTS (SELECT FROM aevum_task_rpc.list_tasks(key_id,secret,jsonb_build_object('project_id',foreign_project))) THEN
    RAISE EXCEPTION 'Reader returned a row in another workspace';
  END IF;
  SELECT value INTO STRICT row FROM aevum_task_rpc.list_tasks(key_id,secret,jsonb_build_object('project_id',project)) AS result(value);
  IF row->>'description' IS DISTINCT FROM 'Constrained role task' THEN
    RAISE EXCEPTION 'Authorized constrained role read did not return the task';
  END IF;
  IF NOT EXISTS (SELECT FROM aevum_task_rpc.task_for_update(key_id,secret,(row->>'id')::uuid) AS t
    WHERE t.project_id=project AND t.version=1) THEN
    RAISE EXCEPTION 'Constrained lookup did not return the current task version';
  END IF;
  IF EXISTS (SELECT FROM aevum_task_rpc.top_tasks(key_id,secret,jsonb_build_object('project_id',foreign_project))) THEN
    RAISE EXCEPTION 'Constrained ranking returned tasks outside the key workspace';
  END IF;
  BEGIN
    PERFORM aevum_task_rpc.memory(key_id,repeat('b',64),'context',jsonb_build_object('project_id',project));
    RAISE EXCEPTION 'Memory RPC accepted the wrong agent secret';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF aevum_task_rpc.memory(key_id,secret,'context',jsonb_build_object('project_id',project))->'project'->>'id'
      IS DISTINCT FROM project::text
    OR aevum_task_rpc.memory(key_id,secret,'context',jsonb_build_object('project_id',foreign_project)) IS NOT NULL THEN
    RAISE EXCEPTION 'Credential-bound context did not preserve project isolation';
  END IF;
  BEGIN
    PERFORM aevum_task_rpc.write_task(key_id,secret,'create',jsonb_build_object('project_id',project,'description','Denied task'));
    RAISE EXCEPTION 'Read-only key could create a task';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.write_task(key_id,secret,'update',jsonb_build_object('task_id',row->>'id','version',1,
      'fields',jsonb_build_object('status','done')));
    RAISE EXCEPTION 'Read-only key could update a task';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  RESET ROLE;
  UPDATE public.agent_permissions AS ap SET can_assign=true WHERE ap.agent_key_id=key_id;
  SET LOCAL ROLE aevum_task_reader;
  BEGIN
    PERFORM aevum_task_rpc.write_task(key_id,secret,'assign',
      jsonb_build_object('project_id',foreign_project,'department_id',department,'description','Denied assignment'));
    RAISE EXCEPTION 'Assignment could target another workspace';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  row := aevum_task_rpc.write_task(key_id,secret,'assign',jsonb_build_object('project_id',project,
    'department_id',department,'description','Authorized assignment','actor_id',outsider,'created_by_id',outsider));
  IF row->>'department_id' IS DISTINCT FROM department::text OR row->>'created_by_id' IS DISTINCT FROM key_id::text THEN
    RAISE EXCEPTION 'Assignment did not bind the proven actor and department';
  END IF;

  RESET ROLE;
  IF NOT EXISTS (SELECT FROM public.event_log WHERE target_id=(row->>'id')::uuid AND actor_id=key_id::text) THEN
    RAISE EXCEPTION 'Assignment did not record the proven actor';
  END IF;
  UPDATE public.agent_keys AS a SET role='manager' WHERE a.id=key_id;
  SET LOCAL ROLE aevum_task_reader;
  SELECT value INTO STRICT row FROM aevum_task_rpc.provenance(key_id,secret,
    jsonb_build_object('project_id',project,'target_type','task','limit',1)) AS result(value);
  IF row->>'actor_id' IS DISTINCT FROM key_id::text
    OR EXISTS (SELECT FROM aevum_task_rpc.provenance(key_id,secret,jsonb_build_object('project_id',project,
      'target_type','task','before_time',row->>'created_at','before_id',row->>'id','limit',1))) THEN
    RAISE EXCEPTION 'Scoped task audit pagination returned the wrong actor or repeated a row';
  END IF;
  BEGIN
    PERFORM aevum_task_rpc.write_task(key_id,repeat('b',64),'assign',
      jsonb_build_object('project_id',project,'department_id',department,'description','Denied assignment'));
    RAISE EXCEPTION 'Writer accepted the wrong agent secret';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  RESET ROLE;
  UPDATE public.agent_keys AS a SET is_active=false WHERE a.id=key_id;
  IF NOT EXISTS (SELECT FROM public.agent_keys AS a WHERE a.id=key_id AND a.last_used_at IS NOT NULL) THEN
    RAISE EXCEPTION 'Authentication did not record key usage';
  END IF;
  SET LOCAL ROLE aevum_task_reader;
  BEGIN
    PERFORM aevum_task_rpc.list_tasks(key_id,secret,jsonb_build_object('project_id',project));
    RAISE EXCEPTION 'Reader accepted a revoked agent secret';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF aevum_task_rpc.agent_context(key_id,secret) IS DISTINCT FROM '{"isActive":false}'::jsonb
    OR aevum_task_rpc.agent_context(key_id,repeat('b',64)) IS NOT NULL THEN
    RAISE EXCEPTION 'Revoked key did not fail closed or unrelated caller could identify it';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
