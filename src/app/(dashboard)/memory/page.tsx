import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { Button } from '@/components/ui/button';
import { getWorkspaceForUser } from '@/lib/services/workspace';
import { createClient } from '@/lib/supabase/server';
import { Correction, Lifecycle, SemanticSearch } from './forms';
import { clause, reviewDetail, reviewList, uuid, version } from './model';

const panel =
  'rounded-lg border border-slate-300 bg-white p-4 dark:border-slate-700 dark:bg-slate-900';

function unavailable(message: string) {
  return <output className={`block ${panel}`}>{message}</output>;
}

type SearchParams = Record<string, string | string[] | undefined>;

export default async function MemoryPage({
  searchParams,
}: {
  searchParams: Promise<SearchParams>;
}) {
  const params = await searchParams;
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect('/login');
  const workspace = await getWorkspaceForUser(supabase);
  const title = <h1 className="text-2xl font-bold">Workspace memory</h1>;
  if (workspace.owner_id !== user.id) {
    return (
      <div className="space-y-4">
        {title}
        {unavailable('Only the workspace owner can review shared memory.')}
      </div>
    );
  }
  if (params.id !== undefined) {
    const id = uuid.safeParse(params.id);
    const requested = version.safeParse(params.version);
    if (!id.success || (params.version !== undefined && !requested.success)) {
      return (
        <div className="space-y-4">
          {title}
          {unavailable('Memory or revision is unavailable.')}
        </div>
      );
    }
    const response = await supabase.rpc('aevum_review_memory', {
      p_workspace: workspace.id,
      p_id: id.data,
      p_version: requested.data ?? null,
    });
    if (response.error) throw new Error('Could not load memory revision');
    const detail = reviewDetail.safeParse(response.data);
    if (response.data !== null && !detail.success)
      throw new Error('Invalid memory revision response');
    const current = detail.data?.memory;
    if (!current || !detail.data) {
      return (
        <div className="space-y-4">
          {title}
          {unavailable('Memory or revision is unavailable.')}
        </div>
      );
    }
    const isCurrent = current.version === detail.data.latest_version;
    return (
      <div className="space-y-5">
        <Link className="underline" href="/memory">
          Back to memory explorer
        </Link>
        <h1 className="text-2xl font-bold">
          {current.kind} · revision {current.version}
        </h1>
        <section aria-label="Memory details" className={`${panel} space-y-3`}>
          <p className="whitespace-pre-wrap break-words">{current.content}</p>
          <p className="break-words">Source: {current.source}</p>
          <p>
            {current.verification} · {current.scope} {current.archived ? '· archived' : ''}
          </p>
          <p className="break-words">
            Authored by {current.author_type} {current.authored_by}
          </p>
          <p>
            Revised <time dateTime={current.revised_at}>{current.revised_at}</time>
          </p>
          <a
            className="underline"
            href={`/memory/export?id=${current.id}&version=${current.version}`}
          >
            Export this revision as JSON
          </a>
        </section>
        <section className={panel}>
          <h2 className="text-lg font-semibold">Recent revisions</h2>
          <ul className="mt-2 space-y-2">
            {detail.data.history.map((entry) => (
              <li key={entry.version}>
                <Link
                  className="underline"
                  href={`/memory?id=${current.id}&version=${entry.version}`}
                >
                  Revision {entry.version}
                </Link>{' '}
                · {entry.verification} · {entry.author_type}
              </li>
            ))}
          </ul>
        </section>
        {isCurrent && (
          <>
            <section className={panel}>
              <h2 className="mb-3 text-lg font-semibold">Correct memory</h2>
              <Correction key={current.version} memory={current} intent={randomUUID()} />
            </section>
            <section className={`${panel} space-y-4`}>
              <h2 className="text-lg font-semibold">Retention</h2>
              {!current.archived && (
                <Lifecycle memory={current} intent={randomUUID()} action="archive" />
              )}
              <Lifecycle memory={current} intent={randomUUID()} action="forget" />
            </section>
          </>
        )}
      </div>
    );
  }

  const project = uuid.safeParse(params.project);
  const input = clause.safeParse(params.q);
  const offset = version.safeParse(params.offset).data ?? 0;
  if (params.project !== undefined && !project.success) {
    return (
      <div className="space-y-4">
        {title}
        {unavailable('Project is unavailable.')}
      </div>
    );
  }
  const response = await supabase.rpc('aevum_review_memory_list', {
    p_workspace: workspace.id,
    p_project: project.data ?? null,
    p_query: input.data ?? null,
    p_offset: Math.min(offset, 10000),
  });
  if (response.error) throw new Error('Could not load workspace memory');
  const result = reviewList.safeParse(response.data);
  if (response.data !== null && !result.success) throw new Error('Invalid memory list response');
  if (!result.data)
    return (
      <div className="space-y-4">
        {title}
        {unavailable('Project or workspace is unavailable.')}
      </div>
    );
  const baseParams = new URLSearchParams();
  if (input.data) baseParams.set('q', input.data);
  if (project.data) baseParams.set('project', project.data);
  const nextParams = new URLSearchParams(baseParams);
  nextParams.set('offset', String(offset + 20));

  return (
    <div className="space-y-5">
      {title}
      <p>
        Review decisions, lessons, session checkpoints, and handoffs. Agent-private records are not
        shown.
      </p>
      <form action="/memory" className="flex flex-wrap items-end gap-3">
        {project.data && <input type="hidden" name="project" value={project.data} />}
        <label className="block min-w-48 flex-1">
          Search shared memory
          <input
            name="q"
            className="min-h-11 w-full rounded-md border border-slate-400 bg-transparent px-3"
            defaultValue={input.data}
            maxLength={256}
          />
        </label>
        <Button type="submit">Search</Button>
        {project.data && (
          <Link className="py-2 underline" href="/memory">
            All projects
          </Link>
        )}
      </form>
      <SemanticSearch />
      <section aria-labelledby="memory-records" className={panel}>
        <h2 id="memory-records" className="text-lg font-semibold">
          Records
        </h2>
        {result.data.items.length === 0 && (
          <output className="mt-2 block">No matching memory.</output>
        )}
        <ul className="mt-2 divide-y divide-slate-300 dark:divide-slate-700">
          {result.data.items.map((item) => (
            <li key={item.id} className="py-3">
              <Link className="break-words underline" href={`/memory?id=${item.id}`}>
                {item.excerpt}
              </Link>
              <p>
                {item.kind} · {item.verification} · revision {item.version}{' '}
                {item.archived ? '· archived' : ''}
              </p>
            </li>
          ))}
        </ul>
        {result.data.has_more && offset < 10000 && (
          <Link className="underline" href={`/memory?${nextParams}`}>
            Next records
          </Link>
        )}
        {offset > 0 && (
          <Link className="ml-3 underline" href={`/memory?${baseParams}`}>
            First records
          </Link>
        )}
      </section>
      <section aria-labelledby="memory-audit" className={panel}>
        <h2 id="memory-audit" className="text-lg font-semibold">
          Recent memory audit
        </h2>
        {result.data.audit.length === 0 && <p className="mt-2">No memory events.</p>}
        <ul className="mt-2 space-y-2">
          {result.data.audit.map((event) => (
            <li
              key={`${event.memory_id}-${event.version}-${event.operation}`}
              className="break-words"
            >
              {event.operation} · revision {event.version} · {event.actor_type} {event.actor_id}{' '}
              <time dateTime={event.created_at}>{event.created_at}</time>
            </li>
          ))}
        </ul>
      </section>
    </div>
  );
}
