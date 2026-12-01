DO $$
DECLARE
  maintenance text[] := ARRAY['cleanup_event_log','cleanup_rate_limits','cleanup_auth_rate_limits','cleanup_dead_webhooks',
    'aggregate_workspace_usage','process_webhook_retries','notify_webhook_subscribers','handle_new_user'];
  dashboard text[] := ARRAY['ensure_user_workspace','get_user_workspace_ids'];
  pinned text[] := ARRAY['get_tasks_page','prevent_event_log_mutation','update_updated_at','prevent_workspace_reassignment','check_dependency_cycle'];
  bad record;
BEGIN
  FOR bad IN
    SELECT p.oid::regprocedure AS sig, r.name AS role_name
    FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid = p.pronamespace
    CROSS JOIN (VALUES ('anon'),('authenticated'),('service_role')) AS r(name)
    WHERE n.nspname = 'public' AND p.proname = ANY (maintenance) AND has_function_privilege(r.name, p.oid, 'EXECUTE')
  LOOP
    RAISE EXCEPTION 'Maintenance function % is executable by %', bad.sig, bad.role_name;
  END LOOP;

  FOR bad IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = ANY (dashboard)
      AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR NOT has_function_privilege('authenticated', p.oid, 'EXECUTE'))
  LOOP
    RAISE EXCEPTION 'Dashboard function % must be closed to anon and open to authenticated users', bad.sig;
  END LOOP;

  FOR bad IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = ANY (pinned) AND coalesce(p.proconfig, '{}'::text[]) @> ARRAY['search_path=public'] IS NOT TRUE
  LOOP
    RAISE EXCEPTION 'Function % has a mutable search_path', bad.sig;
  END LOOP;

  -- The Data API role must not be able to purge the append-only audit log.
  SET LOCAL ROLE anon;
  BEGIN
    PERFORM public.cleanup_event_log();
    RAISE EXCEPTION 'Anonymous role purged the audit log';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RESET ROLE;
END
$$;
