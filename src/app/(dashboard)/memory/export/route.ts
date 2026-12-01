import { getWorkspaceForUser } from '@/lib/services/workspace';
import { createClient } from '@/lib/supabase/server';
import { reviewDetail, uuid, version } from '../model';

export async function GET(request: Request): Promise<Response> {
  const params = new URL(request.url).searchParams;
  const id = uuid.safeParse(params.get('id'));
  const revision = version.safeParse(params.get('version'));
  const headers = { 'Cache-Control': 'private, no-store' };
  if (!id.success || !revision.success) return new Response(null, { status: 400, headers });
  const supabase = await createClient();
  if (!(await supabase.auth.getUser()).data.user)
    return new Response(null, { status: 401, headers });
  const workspace = await getWorkspaceForUser(supabase);
  const response = await supabase.rpc('aevum_review_memory', {
    p_workspace: workspace.id,
    p_id: id.data,
    p_version: revision.data,
  });
  if (response.error) return new Response(null, { status: 500, headers });
  const detail = reviewDetail.safeParse(response.data);
  if (response.data !== null && !detail.success)
    return new Response(null, { status: 500, headers });
  if (!detail.data?.memory) return new Response(null, { status: 404, headers });
  return Response.json(detail.data.memory, {
    headers: {
      ...headers,
      'Content-Disposition': `attachment; filename="memory-${id.data}-v${revision.data}.json"`,
    },
  });
}
