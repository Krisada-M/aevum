-- Preserve the human dashboard's task RPCs without granting them to anonymous callers.
REVOKE EXECUTE ON FUNCTION public.create_task_with_event(jsonb),
  public.update_task_with_events(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_task_with_event(jsonb),
  public.update_task_with_events(jsonb) TO authenticated, service_role;

-- Only MCP calls this RPC; dashboard mutations do not need it.
REVOKE EXECUTE ON FUNCTION public.set_task_dependencies(jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_task_dependencies(jsonb) TO service_role;

NOTIFY pgrst, 'reload schema';
