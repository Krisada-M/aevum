'use server';

import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { z } from 'zod';
import { getWorkspaceForUser } from '@/lib/services/workspace';
import { createClient } from '@/lib/supabase/server';
import { type Match, memoryText, reviewList, uuid, verification, version } from './model';

const common = z.object({ id: uuid, key: uuid, version });
const correction = z.object({
  content: memoryText.max(2048),
  source: memoryText.max(512),
  verification,
});
const embedding = z
  .array(z.number().min(-1e10).max(1e10))
  .min(1)
  .max(4096)
  .refine((values) => values.some((value) => value !== 0));

export async function changeMemory(_previous: string, form: FormData): Promise<string> {
  const record = common.safeParse({
    id: form.get('id'),
    key: form.get('key'),
    version: form.get('version'),
  });
  if (!record.success) return 'Invalid revision. Reload and try again.';
  const action = form.get('action');
  if (action !== 'correct' && action !== 'archive' && action !== 'forget') return 'Invalid action.';
  if (action === 'forget' && form.get('confirm') !== 'on') return 'Confirm permanent deletion.';
  const edit = correction.safeParse({
    content: form.get('content'),
    source: form.get('source'),
    verification: form.get('verification'),
  });
  if (action === 'correct' && !edit.success)
    return 'Supply bounded content, source, and verification without credentials.';
  const supabase = await createClient();
  if (!(await supabase.auth.getUser()).data.user) return 'Sign in to change memory.';
  const workspace = await getWorkspaceForUser(supabase);
  const written = await supabase.rpc('aevum_review_memory_write', {
    p_workspace: workspace.id,
    p_id: record.data.id,
    p_version: record.data.version,
    p_key: record.data.key,
    p_action: action,
    p_content: edit.data?.content ?? null,
    p_source: edit.data?.source ?? null,
    p_verification: edit.data?.verification ?? null,
  });
  const { error } = written;
  if (error?.code === 'AE002' || error?.code === 'AE001')
    return 'Revision changed. Reload before trying again.';
  if (error) return 'Could not save memory.';
  if (!written.data) return 'Memory is missing or unavailable.';
  revalidatePath('/memory');
  if (action === 'forget') redirect('/memory');
  redirect(`/memory?id=${record.data.id}`);
}

interface SemanticState {
  matches?: Match[];
  error?: string;
}

export async function searchMemory(
  _previous: SemanticState,
  form: FormData,
): Promise<SemanticState> {
  const input = z
    .object({ model: z.string().regex(/^[a-zA-Z0-9._/@:-]{1,128}$/), raw: z.string().max(80000) })
    .safeParse({ model: form.get('model'), raw: form.get('embedding') });
  if (!input.success) return { error: 'Supply a model revision and its query vector.' };
  let json: unknown;
  try {
    json = JSON.parse(input.data.raw);
  } catch {
    return { error: 'Embedding must be a JSON array.' };
  }
  const vector = embedding.safeParse(json);
  if (!vector.success)
    return { error: 'Embedding must contain 1–4,096 finite numbers with nonzero magnitude.' };
  const supabase = await createClient();
  if (!(await supabase.auth.getUser()).data.user) return { error: 'Sign in to search memory.' };
  const workspace = await getWorkspaceForUser(supabase);
  const response = await supabase.rpc('aevum_review_memory_list', {
    p_workspace: workspace.id,
    p_project: null,
    p_query: null,
    p_offset: 0,
    p_model: input.data.model,
    p_embedding: vector.data,
  });
  if (response.error) return { error: 'Could not search memory.' };
  if (response.data === null) return { error: 'Memory is unavailable.' };
  const result = reviewList.safeParse(response.data);
  return result.success
    ? { matches: result.data.items }
    : { error: 'Could not read search results.' };
}
