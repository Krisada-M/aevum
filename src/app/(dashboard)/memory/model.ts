import { z } from 'zod';

export const verification = z.enum(['verified', 'reported', 'inferred', 'hypothesis']);
const timestamp = z.iso.datetime({ offset: true });
const actor = z.enum(['agent', 'human']);
const scope = z.enum(['project', 'workspace', 'cross_project']);

export const reviewList = z.object({
  items: z.array(
    z.object({
      id: z.uuid(),
      kind: z.string(),
      scope,
      project_id: z.uuid().nullable(),
      version: z.number().int().positive(),
      excerpt: z.string(),
      created_at: timestamp,
      verification,
      archived: z.boolean(),
    }),
  ),
  audit: z.array(
    z.object({
      memory_id: z.uuid(),
      version: z.number().int().positive(),
      operation: z.enum(['stored', 'revised', 'forgotten']),
      actor_id: z.uuid(),
      actor_type: actor,
      created_at: timestamp,
    }),
  ),
  has_more: z.boolean(),
});

export const reviewDetail = z.object({
  latest_version: z.number().int().positive(),
  memory: z
    .object({
      id: z.uuid(),
      project_id: z.uuid().nullable(),
      scope,
      kind: z.string(),
      content: z.string(),
      source: z.string(),
      version: z.number().int().positive(),
      verification,
      archived: z.boolean(),
      created_at: timestamp,
      revised_at: timestamp,
      author_type: actor,
      authored_by: z.uuid(),
      owner_agent_id: z.uuid(),
      expires_at: timestamp.nullable(),
      tags: z.array(z.string()).optional(),
      metadata: z.record(z.string(), z.string()).optional(),
      sensitivity: z.enum(['internal', 'restricted']).optional(),
      supersedes_id: z.uuid().nullable().optional(),
    })
    .nullable(),
  history: z.array(
    z.object({
      version: z.number().int().positive(),
      created_at: timestamp,
      verification,
      authored_by: z.uuid(),
      author_type: actor,
      archived: z.boolean(),
    }),
  ),
});

export const uuid = z.uuid();
export const version = z.coerce.number().int().min(1).max(2147483647);
export const clause = z.string().trim().max(256);
export const memoryText = z
  .string()
  .trim()
  .min(1)
  .refine(
    (value) => !/wb_[0-9a-f-]{36}_[0-9a-f]{64}|-----BEGIN [A-Z ]*PRIVATE KEY-----/i.test(value),
    'Remove credentials before saving.',
  );

export type Memory = NonNullable<z.infer<typeof reviewDetail>['memory']>;
export type Match = z.infer<typeof reviewList>['items'][number];
