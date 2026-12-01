DO $$
<<task_dependency_scope>>
DECLARE
  owner_id uuid := gen_random_uuid();
  actor uuid := gen_random_uuid();
  secret text := repeat('a',64);
  ws uuid;
  project uuid := gen_random_uuid();
  hidden_project uuid := gen_random_uuid();
  other_department uuid := gen_random_uuid();
  visible_blocker uuid := gen_random_uuid();
  hidden_blocker uuid := gen_random_uuid();
  department_blocker uuid := gen_random_uuid();
  candidate uuid;
  created public.tasks;
  updated public.tasks;
  input jsonb;
  patch jsonb;
BEGIN
  INSERT INTO auth.users(id,email) VALUES (owner_id,owner_id || '@example.invalid');
  SELECT w.id INTO STRICT ws FROM public.workspaces AS w WHERE w.owner_id = task_dependency_scope.owner_id;
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES
    (project,'Visible',project::text,ws),(hidden_project,'Hidden',hidden_project::text,ws);
  INSERT INTO public.departments(id,name,slug,workspace_id) VALUES (other_department,'Restricted',other_department::text,ws);
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by)
  VALUES (actor,'Dependency agent','worker',encode(sha256(convert_to(secret,'UTF8')),'hex'),'aaaaaaaa',ws,owner_id);
  INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create,can_update)
  VALUES (actor,project,ws,true,true,true);
  INSERT INTO public.tasks(id,project_id,workspace_id,department_id,description,created_by_type,created_by_id,
    updated_by_type,updated_by_id,source)
  VALUES (visible_blocker,project,ws,NULL,'Visible blocker','human',owner_id::text,'human',owner_id::text,'ui'),
    (hidden_blocker,hidden_project,ws,NULL,'Other project blocker','human',owner_id::text,'human',owner_id::text,'ui'),
    (department_blocker,project,ws,other_department,'Restricted department blocker','human',owner_id::text,'human',owner_id::text,'ui');
  input := jsonb_build_object('project_id',project,'description','Dependency test');

  BEGIN
    PERFORM aevum_task_rpc.write_task(actor,secret,'create',input || jsonb_build_object('blocked_by',jsonb_build_array(hidden_blocker)));
    RAISE EXCEPTION 'Cross-project blocker was accepted on creation';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'dependency_not_found:%' THEN RAISE; END IF;
  END;

  created := jsonb_populate_record(NULL::public.tasks,aevum_task_rpc.write_task(actor,secret,'create',input));
  patch := jsonb_build_object('task_id',created.id,'version',created.version,
    'fields',jsonb_build_object('description','Changed alongside blocker'));
  FOREACH candidate IN ARRAY ARRAY[hidden_blocker, gen_random_uuid()] LOOP
    BEGIN
      PERFORM aevum_task_rpc.write_task(actor,secret,'update',patch || jsonb_build_object('add_blocked_by',jsonb_build_array(candidate)));
      RAISE EXCEPTION 'Unresolvable blocker was accepted during update';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'dependency_not_found:%' THEN RAISE; END IF;
    END;
  END LOOP;
  IF NOT EXISTS (SELECT FROM public.tasks WHERE id=created.id AND description=created.description AND version=created.version)
    OR EXISTS (SELECT FROM public.event_log WHERE target_id=created.id AND event_type='task.updated') THEN
    RAISE EXCEPTION 'A rejected blocker partially committed edits or events';
  END IF;
  updated := jsonb_populate_record(NULL::public.tasks,aevum_task_rpc.write_task(actor,secret,'update',
    patch || jsonb_build_object('add_blocked_by',jsonb_build_array(visible_blocker))));
  IF updated.description IS DISTINCT FROM 'Changed alongside blocker' OR updated.version <= created.version
    OR NOT EXISTS (SELECT FROM public.task_dependencies WHERE task_id=created.id AND blocked_by_task_id=visible_blocker)
    OR NOT EXISTS (SELECT FROM public.event_log WHERE target_id=created.id AND event_type='task.dependency_added' AND actor_id=actor::text) THEN
    RAISE EXCEPTION 'A valid combined update did not persist the edit, blocker and audit event';
  END IF;

  BEGIN
    PERFORM aevum_task_rpc.write_task(actor,secret,'update',patch || jsonb_build_object('task_id',visible_blocker,'version',1,
      'add_blocked_by',jsonb_build_array(created.id)));
    RAISE EXCEPTION 'Cycle was accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'dependency_cycle:%' THEN RAISE; END IF;
  END;
  IF NOT EXISTS (SELECT FROM public.tasks WHERE id=visible_blocker AND description='Visible blocker' AND version=1)
    OR EXISTS (SELECT FROM public.event_log WHERE target_id=visible_blocker AND event_type='task.updated') THEN
    RAISE EXCEPTION 'Cycle rejection did not roll back preceding field edit and audit';
  END IF;

  UPDATE public.agent_permissions AS ap SET department_id=other_department WHERE ap.agent_key_id=actor;
  BEGIN
    PERFORM aevum_task_rpc.write_task(actor,secret,'create',input ||
      jsonb_build_object('department_id',other_department,'blocked_by',jsonb_build_array(visible_blocker)));
    RAISE EXCEPTION 'Department-only agent attached a blocker outside its scope';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'dependency_not_found:%' THEN RAISE; END IF;
  END;
  created := jsonb_populate_record(NULL::public.tasks,aevum_task_rpc.write_task(actor,secret,'create',
    input || jsonb_build_object('department_id',other_department,'blocked_by',jsonb_build_array(department_blocker))));
  IF NOT EXISTS (SELECT FROM public.task_dependencies WHERE task_id=created.id AND blocked_by_task_id=department_blocker) THEN
    RAISE EXCEPTION 'Authorized department blocker did not persist';
  END IF;

  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
