DO $$
DECLARE
  grant_check record;
  browser_role name;
BEGIN
  FOREACH browser_role IN ARRAY ARRAY['authenticated', 'anon']::name[]
  LOOP
    IF has_any_column_privilege(browser_role, 'public.tasks', 'INSERT, UPDATE')
      OR has_table_privilege(browser_role, 'public.tasks', 'DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'Browser role % has direct task mutation grants', browser_role;
    END IF;
  END LOOP;

  FOR grant_check IN
    SELECT * FROM (VALUES
      ('anon', 'create_task_with_event', false),
      ('anon', 'update_task_with_events', false),
      ('authenticated', 'create_task_with_event', true),
      ('authenticated', 'update_task_with_events', true),
      ('service_role', 'create_task_with_event', false),
      ('service_role', 'update_task_with_events', false)
    ) AS expected(role_name, rpc, may_execute)
  LOOP
    IF has_function_privilege(grant_check.role_name, 'public.' || grant_check.rpc || '(jsonb)', 'EXECUTE')
      IS DISTINCT FROM grant_check.may_execute THEN
      RAISE EXCEPTION 'Unexpected execute privilege: % on % (expected %)',
        grant_check.role_name, grant_check.rpc, grant_check.may_execute;
    END IF;
  END LOOP;
  IF to_regprocedure('public.set_task_dependencies(jsonb)') IS NOT NULL
    OR has_function_privilege('service_role', 'aevum_private.set_task_dependencies(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Standalone dependency mutation is callable outside the guarded update';
  END IF;
  IF to_regproc('public.aevum_agent_tasks_page') IS NOT NULL
    OR has_function_privilege('anon', to_regproc('aevum_private.agent_tasks_page'), 'EXECUTE') IS DISTINCT FROM false
    OR has_function_privilege('authenticated', to_regproc('aevum_private.agent_tasks_page'), 'EXECUTE') IS DISTINCT FROM false
    OR has_function_privilege('service_role', to_regproc('aevum_private.agent_tasks_page'), 'EXECUTE') IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Agent task page must not be callable through the Data API';
  END IF;
  IF has_function_privilege('service_role','public.get_top_tasks(uuid,uuid,uuid,text,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'Legacy task ranking still callable through the service role';
  END IF;
  IF to_regprocedure('public.increment_rate_limit(uuid)') IS NOT NULL
    OR to_regprocedure('public.increment_auth_rate_limit(text)') IS NOT NULL
    OR to_regprocedure('public.check_auth_rate_limit(text)') IS NOT NULL THEN
    RAISE EXCEPTION 'Legacy rate counters are still callable through the Data API';
  END IF;
END;
$$;
