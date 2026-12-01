DO $$
DECLARE
  tenant_owner uuid := gen_random_uuid();
  other_owner uuid := gen_random_uuid();
  ws uuid;
  other_ws uuid;
  manager uuid := gen_random_uuid();
  peer uuid := gen_random_uuid();
  worker uuid := gen_random_uuid();
  retired uuid := gen_random_uuid();
  manager_secret text := repeat('a',64);
  peer_secret text := repeat('c',64);
  worker_secret text := repeat('b',64);
  retired_secret text := repeat('d',64);
  project uuid := gen_random_uuid();
  peer_project uuid := gen_random_uuid();
  foreign_project uuid := gen_random_uuid();
  department uuid := gen_random_uuid();
  archived_department uuid := gen_random_uuid();
  foreign_department uuid := gen_random_uuid();
  context jsonb;
  item jsonb;
  created jsonb;
  peer_created jsonb;
  listing jsonb;
  discovered jsonb;
BEGIN
  INSERT INTO auth.users(id,email) VALUES (tenant_owner,tenant_owner || '@example.invalid'),
    (other_owner,other_owner || '@example.invalid');
  SELECT w.id INTO STRICT ws FROM public.workspaces AS w WHERE w.owner_id=tenant_owner;
  SELECT w.id INTO STRICT other_ws FROM public.workspaces AS w WHERE w.owner_id=other_owner;
  INSERT INTO public.app_settings(workspace_id,department_required) VALUES (ws,true)
    ON CONFLICT (workspace_id) DO UPDATE SET department_required=true;
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES (project,'Surface','surface',ws),
    (peer_project,'Peer surface','peer-surface',ws),(foreign_project,'Foreign surface','foreign-surface',other_ws);
  INSERT INTO public.departments(id,name,slug,workspace_id,is_archived) VALUES
    (department,'Surface team','surface-team',ws,false),(archived_department,'Old team','old-team',ws,true),
    (foreign_department,'Foreign team','foreign-team',other_ws,false);
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,is_active,workspace_id,created_by) VALUES
    (manager,'Surface manager','manager',encode(sha256(convert_to(manager_secret,'UTF8')),'hex'),'aaaaaaaa',true,ws,tenant_owner),
    (peer,'Peer manager','manager',encode(sha256(convert_to(peer_secret,'UTF8')),'hex'),'cccccccc',true,ws,tenant_owner),
    (worker,'Surface worker','worker',encode(sha256(convert_to(worker_secret,'UTF8')),'hex'),'bbbbbbbb',true,ws,tenant_owner),
    (retired,'Retired worker','worker',encode(sha256(convert_to(retired_secret,'UTF8')),'hex'),'dddddddd',false,ws,tenant_owner);
  INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read) VALUES
    (manager,project,ws,true),(worker,project,ws,true),(retired,project,ws,true),(peer,peer_project,ws,true);
  INSERT INTO public.agent_capabilities(agent_key_id,skills,description,workspace_id)
    VALUES (worker,ARRAY['sql','mcp'],'Surface worker skills',ws);

  SET LOCAL ROLE aevum_task_reader;

  context := aevum_task_rpc.agent_context(manager,manager_secret);
  IF context->'departmentRequired' IS DISTINCT FROM 'true'::jsonb THEN
    RAISE EXCEPTION 'Agent context did not expose the workspace department setting';
  END IF;

  -- Department lookup is tenant-scoped and accepts a UUID or a slug.
  item := aevum_task_rpc.lookup_department(worker,worker_secret,department::text);
  IF (item->>'id')::uuid <> department OR (item->>'is_archived')::boolean THEN RAISE EXCEPTION 'Department UUID lookup failed'; END IF;
  item := aevum_task_rpc.lookup_department(worker,worker_secret,'surface-team');
  IF (item->>'id')::uuid <> department THEN RAISE EXCEPTION 'Department slug lookup failed'; END IF;
  item := aevum_task_rpc.lookup_department(worker,worker_secret,'old-team');
  IF (item->>'is_archived')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Archived department was not flagged'; END IF;
  IF aevum_task_rpc.lookup_department(worker,worker_secret,foreign_department::text) IS NOT NULL
    OR aevum_task_rpc.lookup_department(worker,worker_secret,'foreign-team') IS NOT NULL THEN
    RAISE EXCEPTION 'Department lookup disclosed another workspace';
  END IF;
  BEGIN
    PERFORM aevum_task_rpc.lookup_department(worker,repeat('e',64),'surface-team');
    RAISE EXCEPTION 'Department lookup accepted the wrong secret';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.lookup_department(retired,retired_secret,'surface-team');
    RAISE EXCEPTION 'Department lookup accepted a deactivated key';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- Webhooks: managers manage only their own subscriptions on projects they hold.
  BEGIN
    PERFORM aevum_task_rpc.manage_webhooks(worker,worker_secret,'list',NULL,'{}'::jsonb);
    RAISE EXCEPTION 'Worker reached webhook management';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  created := aevum_task_rpc.manage_webhooks(manager,manager_secret,'create',NULL,jsonb_build_object(
    'project_id',project,'url','https://example.invalid/hook','event_types',jsonb_build_array('task.completed','task.failed'),
    'secret',repeat('f',64)));
  IF (created->>'project_id')::uuid <> project OR created ? 'secret' OR created->>'url' <> 'https://example.invalid/hook' THEN
    RAISE EXCEPTION 'Webhook creation returned the wrong shape';
  END IF;
  peer_created := aevum_task_rpc.manage_webhooks(peer,peer_secret,'create',NULL,jsonb_build_object(
    'project_id',peer_project,'url','https://example.invalid/peer','event_types',jsonb_build_array('task.created'),
    'secret',repeat('9',64)));
  BEGIN
    PERFORM aevum_task_rpc.manage_webhooks(manager,manager_secret,'create',NULL,jsonb_build_object(
      'project_id',peer_project,'url','https://example.invalid/x','event_types',jsonb_build_array('task.created'),'secret',repeat('f',64)));
    RAISE EXCEPTION 'Manager subscribed to a project without a grant';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_webhooks(manager,manager_secret,'create',NULL,jsonb_build_object(
      'project_id',foreign_project,'url','https://example.invalid/x','event_types',jsonb_build_array('task.created'),'secret',repeat('f',64)));
    RAISE EXCEPTION 'Manager subscribed to a foreign workspace project';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  FOR item IN SELECT * FROM jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('project_id',project,'url','http://example.invalid/hook','event_types',jsonb_build_array('task.created'),'secret',repeat('f',64)),
    jsonb_build_object('project_id',project,'url','https://example.invalid/hook','event_types',jsonb_build_array('task.exploded'),'secret',repeat('f',64)),
    jsonb_build_object('project_id',project,'url','https://example.invalid/hook','event_types','[]'::jsonb,'secret',repeat('f',64)),
    jsonb_build_object('project_id',project,'url','https://example.invalid/hook','event_types',jsonb_build_array('task.created'),'secret','short'),
    jsonb_build_object('project_id',project,'url','https://example.invalid/hook','event_types',jsonb_build_array('task.created'),'secret',repeat('f',64),'is_active',false)
  )) LOOP
    BEGIN
      PERFORM aevum_task_rpc.manage_webhooks(manager,manager_secret,'create',NULL,item);
      RAISE EXCEPTION 'Malformed webhook was accepted: %', item;
    EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
    END;
  END LOOP;

  listing := aevum_task_rpc.manage_webhooks(manager,manager_secret,'list',NULL,'{}'::jsonb);
  IF jsonb_array_length(listing->'subscriptions') <> 1 OR listing::text LIKE '%' || repeat('f',64) || '%'
    OR listing->'subscriptions'->0->>'id' <> created->>'id' THEN
    RAISE EXCEPTION 'Webhook list leaked another manager subscription or the secret';
  END IF;
  PERFORM aevum_task_rpc.manage_webhooks(manager,manager_secret,'delete',(peer_created->>'id')::uuid,'{}'::jsonb);
  IF jsonb_array_length(aevum_task_rpc.manage_webhooks(peer,peer_secret,'list',NULL,'{}'::jsonb)->'subscriptions') <> 1 THEN
    RAISE EXCEPTION 'A manager deleted another manager subscription';
  END IF;
  PERFORM aevum_task_rpc.manage_webhooks(manager,manager_secret,'delete',(created->>'id')::uuid,'{}'::jsonb);
  IF jsonb_array_length(aevum_task_rpc.manage_webhooks(manager,manager_secret,'list',NULL,'{}'::jsonb)->'subscriptions') <> 0 THEN
    RAISE EXCEPTION 'Own webhook was not deleted';
  END IF;

  -- Discovery: managers see active keys that hold a grant on a project they hold.
  BEGIN
    PERFORM aevum_task_rpc.discover_agents(worker,worker_secret,project);
    RAISE EXCEPTION 'Worker reached agent discovery';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.discover_agents(manager,manager_secret,peer_project);
    RAISE EXCEPTION 'Manager discovered agents on a project without a grant';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  discovered := aevum_task_rpc.discover_agents(manager,manager_secret,project);
  IF jsonb_array_length(discovered) <> 2
    OR NOT EXISTS (SELECT FROM jsonb_array_elements(discovered) AS a(value) WHERE (a.value->>'id')::uuid=worker
      AND a.value->'capabilities'->'skills' = '["sql","mcp"]'::jsonb)
    OR NOT EXISTS (SELECT FROM jsonb_array_elements(discovered) AS a(value) WHERE (a.value->>'id')::uuid=manager
      AND a.value->'capabilities' = 'null'::jsonb)
    OR EXISTS (SELECT FROM jsonb_array_elements(discovered) AS a(value) WHERE (a.value->>'id')::uuid=retired)
    OR discovered::text LIKE '%key_hash%' THEN
    RAISE EXCEPTION 'Agent discovery returned the wrong agents or fields: %', discovered;
  END IF;

  -- Request logging binds the row to the verified agent and workspace.
  PERFORM aevum_task_rpc.record_request(worker,worker_secret,'get_tasks',12,'ok',NULL);
  PERFORM aevum_task_rpc.record_request(manager,manager_secret,'tools/call',7,'error','boom');
  BEGIN
    PERFORM aevum_task_rpc.record_request(worker,repeat('e',64),'get_tasks',1,'ok',NULL);
    RAISE EXCEPTION 'Request log accepted the wrong secret';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.record_request(worker,worker_secret,repeat('x',201),1,'ok',NULL);
    RAISE EXCEPTION 'Request log accepted an oversized tool name';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.record_request(worker,worker_secret,'get_tasks',1,'weird',NULL);
    RAISE EXCEPTION 'Request log accepted an unknown status';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;

  RESET ROLE;
  IF (SELECT count(*) FROM public.request_log AS r WHERE r.workspace_id=ws AND r.agent_key_id IN (worker,manager)) <> 2
    OR NOT EXISTS (SELECT FROM public.request_log AS r WHERE r.agent_key_id=worker AND r.tool_name='get_tasks'
      AND r.latency_ms=12 AND r.status='ok' AND r.error_code IS NULL AND r.workspace_id=ws)
    OR NOT EXISTS (SELECT FROM public.request_log AS r WHERE r.agent_key_id=manager AND r.status='error' AND r.error_code='boom') THEN
    RAISE EXCEPTION 'Request log rows were not recorded exactly once with the verified agent';
  END IF;
  IF (SELECT count(*) FROM public.webhook_subscriptions AS s WHERE s.workspace_id=ws) <> 1
    OR NOT EXISTS (SELECT FROM public.webhook_subscriptions AS s WHERE s.agent_key_id=peer AND s.secret=repeat('9',64)) THEN
    RAISE EXCEPTION 'Denied webhook requests changed subscriptions';
  END IF;
  IF EXISTS (SELECT FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid=p.pronamespace
      CROSS JOIN (VALUES ('anon'),('authenticated'),('service_role')) AS r(name)
      WHERE n.nspname='aevum_task_rpc' AND has_function_privilege(r.name,p.oid,'EXECUTE')) THEN
    RAISE EXCEPTION 'A restricted RPC is executable through the Data API roles';
  END IF;
  IF EXISTS (SELECT FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid=p.pronamespace
      WHERE n.nspname='aevum_task_rpc' AND (NOT p.prosecdef OR NOT coalesce(p.proconfig,'{}'::text[]) @> ARRAY['search_path=""'])) THEN
    RAISE EXCEPTION 'A restricted RPC is not security definer with an empty search path';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END
$$;
