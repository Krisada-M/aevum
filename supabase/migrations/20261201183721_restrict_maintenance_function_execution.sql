-- Maintenance and trigger functions run as SECURITY DEFINER. Supabase grants EXECUTE on public functions to the
-- Data API roles by default, so any caller could purge audit history (cleanup_event_log disables the append-only
-- trigger) or run delivery jobs. Scheduled jobs run as the database owner and trigger functions do not need
-- EXECUTE at fire time, so closing these functions does not affect them.
DO $$
DECLARE
  fn record;
BEGIN
  FOR fn IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname IN (
      'cleanup_event_log', 'cleanup_rate_limits', 'cleanup_auth_rate_limits', 'cleanup_dead_webhooks',
      'aggregate_workspace_usage', 'process_webhook_retries', 'notify_webhook_subscribers', 'handle_new_user')
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', fn.sig);
  END LOOP;

  -- The dashboard calls these as a signed-in user, and row policies call get_user_workspace_ids.
  FOR fn IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname IN ('ensure_user_workspace', 'get_user_workspace_ids')
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', fn.sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', fn.sig);
  END LOOP;

  -- Invoker functions that referenced tables without a fixed search_path; none use extension functions.
  FOR fn IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname IN (
      'get_tasks_page', 'prevent_event_log_mutation', 'update_updated_at',
      'prevent_workspace_reassignment', 'check_dependency_cycle')
  LOOP
    EXECUTE format('ALTER FUNCTION %s SET search_path = public', fn.sig);
  END LOOP;
END
$$;

NOTIFY pgrst, 'reload schema';
