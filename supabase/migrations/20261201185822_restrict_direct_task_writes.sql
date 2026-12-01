-- Task mutations must record the verified actor and audit event through an RPC.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.tasks FROM PUBLIC, anon, authenticated;
DROP POLICY ws_insert_tasks ON public.tasks;
DROP POLICY ws_update_tasks ON public.tasks;
DROP POLICY ws_delete_tasks ON public.tasks;

NOTIFY pgrst, 'reload schema';