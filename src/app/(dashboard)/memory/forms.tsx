'use client';

import Link from 'next/link';
import { useActionState } from 'react';
import { Button } from '@/components/ui/button';
import { changeMemory, searchMemory } from './actions';
import { type Memory, verification } from './model';

const fieldClass = 'min-h-11 w-full rounded-md border border-slate-400 bg-transparent px-3 py-2';

export function Correction({ memory, intent }: { memory: Memory; intent: string }) {
  const [message, apply, pending] = useActionState(changeMemory, '');
  return (
    <form action={apply} className="space-y-3">
      <input type="hidden" name="id" value={memory.id} />
      <input type="hidden" name="version" value={memory.version} />
      <input type="hidden" name="key" value={intent} />
      <input type="hidden" name="action" value="correct" />
      <div>
        <label htmlFor="memory-content">Content</label>
        <textarea
          id="memory-content"
          name="content"
          defaultValue={memory.content}
          required
          maxLength={2048}
          rows={5}
          className={fieldClass}
        />
      </div>
      <div>
        <label htmlFor="memory-source">Source</label>
        <input
          id="memory-source"
          name="source"
          defaultValue={memory.source}
          required
          maxLength={512}
          className={fieldClass}
        />
      </div>
      <div>
        <label htmlFor="memory-verification">Verification</label>
        <select
          id="memory-verification"
          name="verification"
          defaultValue={memory.verification}
          className={fieldClass}
        >
          {verification.options.map((status) => (
            <option key={status}>{status}</option>
          ))}
        </select>
      </div>
      <Button type="submit" disabled={pending}>
        {pending ? 'Saving…' : 'Save correction'}
      </Button>
      {message && <p role="alert">{message}</p>}
    </form>
  );
}

export function Lifecycle({
  memory,
  intent,
  action,
}: {
  memory: Memory;
  intent: string;
  action: 'archive' | 'forget';
}) {
  const [message, apply, pending] = useActionState(changeMemory, '');
  const label = action === 'archive' ? 'Archive' : 'Delete permanently';
  return (
    <form action={apply} className="space-y-3">
      <input type="hidden" name="id" value={memory.id} />
      <input type="hidden" name="version" value={memory.version} />
      <input type="hidden" name="key" value={intent} />
      <input type="hidden" name="action" value={action} />
      {action === 'forget' && (
        <label className="flex min-h-11 items-center gap-2">
          <input type="checkbox" name="confirm" required />
          Delete every revision and derived vector from the primary database.
        </label>
      )}
      <Button
        type="submit"
        variant={action === 'forget' ? 'danger' : 'secondary'}
        disabled={pending}
      >
        {pending ? 'Saving…' : label}
      </Button>
      {message && <p role="alert">{message}</p>}
    </form>
  );
}

export function SemanticSearch() {
  const [{ matches, error }, apply, pending] = useActionState(searchMemory, {});
  return (
    <details className="rounded border border-slate-400 p-3">
      <summary className="cursor-pointer">Semantic search with a local embedding</summary>
      <form action={apply} className="mt-3 space-y-3">
        <p>
          Generate a query vector locally with the same model and revision as the indexed memories.
        </p>
        <label className="block">
          Model and revision
          <input name="model" maxLength={128} required className={fieldClass} />
        </label>
        <label className="block">
          Query vector (JSON)
          <textarea name="embedding" rows={3} maxLength={80000} required className={fieldClass} />
        </label>
        <Button type="submit" disabled={pending}>
          {pending ? 'Searching…' : 'Search embeddings'}
        </Button>
      </form>
      {error && <p role="alert">{error}</p>}
      {matches?.length === 0 && <output className="mt-3 block">No similar memories.</output>}
      {matches && matches.length > 0 && (
        <ul aria-label="Semantic results" className="mt-3 space-y-2">
          {matches.map((item) => (
            <li key={item.id}>
              <Link className="underline" href={`/memory?id=${item.id}`}>
                {item.excerpt}
              </Link>
            </li>
          ))}
        </ul>
      )}
    </details>
  );
}
