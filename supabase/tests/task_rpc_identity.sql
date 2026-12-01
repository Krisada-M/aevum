DO $$
DECLARE
  tenant_owner uuid := gen_random_uuid();
  member_id uuid := gen_random_uuid();
  outsider uuid := gen_random_uuid();
  ws uuid;
  project uuid := gen_random_uuid();
  task public.tasks;
  payload jsonb;
BEGIN
  IF to_regprocedure('aevum_private.create_task_with_event(jsonb)') IS NULL THEN
    RAISE EXCEPTION 'Task RPC identity guard is absent';
  END IF;
  INSERT INTO auth.users(id,email) VALUES (tenant_owner,tenant_owner || '@example.invalid'),
    (member_id,member_id || '@example.invalid'), (outsider,outsider || '@example.invalid');
  SELECT id INTO STRICT ws FROM public.workspaces AS w WHERE w.owner_id=tenant_owner;
  INSERT INTO public.workspace_members(workspace_id,user_id,role) VALUES (ws,member_id,'member');
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES (project,'Task identity',project::text,ws);
  payload := jsonb_build_object('workspace_id',ws,'project_id',project,'description','Synthetic task',
    'source','ui','actor_type','human','actor_id',tenant_owner,'created_by_type','human','created_by_id',tenant_owner);

  PERFORM set_config('request.jwt.claim.sub',tenant_owner::text,true);
  SET LOCAL ROLE authenticated;
  task := public.create_task_with_event(payload);
  IF task.id IS NULL OR task.created_by_id IS DISTINCT FROM tenant_owner::text THEN
    RAISE EXCEPTION 'Authorized human task create failed';
  END IF;
  BEGIN
    PERFORM public.create_task_with_event(payload || jsonb_build_object('actor_id',outsider));
    RAISE EXCEPTION 'Mismatched actor accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  PERFORM set_config('request.jwt.claim.sub',outsider::text,true);
  IF EXISTS (SELECT FROM public.tasks AS t WHERE t.id = task.id) THEN
    RAISE EXCEPTION 'Unrelated workspace task is visible';
  END IF;
  BEGIN
    PERFORM public.create_task_with_event(payload || jsonb_build_object('actor_id',outsider,'created_by_id',outsider));
    RAISE EXCEPTION 'Unrelated workspace create accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM public.update_task_with_events(jsonb_build_object('task_id',task.id,'version',1,'actor_type','human',
      'actor_id',outsider,'source','ui','fields',jsonb_build_object('status','done')));
    RAISE EXCEPTION 'Unrelated workspace update accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  PERFORM set_config('request.jwt.claim.sub',member_id::text,true);
  IF NOT EXISTS (SELECT FROM public.tasks AS t WHERE t.id = task.id) THEN
    RAISE EXCEPTION 'Workspace member lost task read access';
  END IF;
  task := public.update_task_with_events(jsonb_build_object('task_id',task.id,'version',1,'actor_type','human',
    'actor_id',member_id,'source','ui','fields',jsonb_build_object('status','done')));
  IF task.status IS DISTINCT FROM 'done' OR task.version IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'Authorized human task update failed or denied mutation changed version';
  END IF;
  IF NOT EXISTS (SELECT FROM public.event_log AS e WHERE e.target_id = task.id
    AND e.event_type = 'task.updated' AND e.field_name = 'status' AND e.actor_id = member_id::text) THEN
    RAISE EXCEPTION 'Task update did not record the verified member in the audit log';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
