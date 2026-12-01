import postgres from 'postgres'
import { parseAgentKey } from '../_shared/auth.ts'
import { inactiveKeyError, unauthorizedError } from '../_shared/errors.ts'
import type { AgentContext } from '../_shared/types.ts'
import type { PermissionGrant } from '../_shared/permissions.ts'

type TaskPageFilters = {
  project_id: string
  department_id: string | null
  status: string | null
  priority: string | null
  updated_after: string | null
  cursor_created_at: string | null
  cursor_id: string | null
  limit: number
  search: string | null
  include_archived: boolean
}

type TaskPageRow = Record<string, unknown> & { created_at: string; id: string }
export type ReadTaskPage = (filters: TaskPageFilters) => Promise<TaskPageRow[]>
type RpcInput = Record<string, postgres.JSONValue | undefined>
type RpcResult = { data: unknown; error: { code?: string; message: string } | null }
export type WriteTask = (action: 'create' | 'assign' | 'update', input: RpcInput) => Promise<RpcResult>
export type MemoryRpc = (action: 'get' | 'list' | 'search' | 'context' | 'store' | 'update' | 'forget' | 'index',
  input: RpcInput) => Promise<RpcResult>
export type ReadTopTasks = (filters: Pick<TaskPageFilters, 'project_id' | 'department_id' | 'status' | 'limit'>) => Promise<TaskPageRow[]>
type ProvenanceFilters = {
  project_id: string
  target_type: string | null
  event_category: string | null
  before_time: string | null
  before_id: string | null
  limit: number
}
export type ReadProvenance = (filters: ProvenanceFilters) => Promise<TaskPageRow[]>
export type ManageGrants = (params: {
  action: 'list' | 'grant' | 'revoke'
  key_id: string
  permissions?: PermissionGrant[]
}) => Promise<RpcResult>
export type ManageAgentKeys = (
  action: 'list' | 'create' | 'update' | 'deactivate' | 'rotate', targetId: string | null, fields: RpcInput,
) => Promise<RpcResult>
export type CatalogKind = 'project' | 'department'
export type ManageCatalog = (
  kind: CatalogKind, action: 'create' | 'rename' | 'archive', targetId: string | null, fields: RpcInput,
) => Promise<RpcResult>
export type LookupDepartment = (input: string) => Promise<RpcResult>
export type ManageWebhooks = (action: 'list' | 'create' | 'delete', targetId: string | null, fields: RpcInput) => Promise<RpcResult>
export type DiscoverAgents = (projectId: string) => Promise<RpcResult>
export type RecordRequest = (entry: { tool: string; latencyMs: number; status: 'ok' | 'error'; errorCode?: string }) => Promise<void>
type TaskUpdateTarget = { project_id: string; department_id: string | null; version: number }
export type AgentTaskRpc = {
  read: ReadTaskPage
  top: ReadTopTasks
  lookup: (taskId: string) => Promise<TaskUpdateTarget | undefined>
  write: WriteTask
  memory: MemoryRpc
  provenance: ReadProvenance
  manageGrants: ManageGrants
  manageKeys: ManageAgentKeys
  manageCatalog: ManageCatalog
  lookupDepartment: LookupDepartment
  manageWebhooks: ManageWebhooks
  discoverAgents: DiscoverAgents
  recordRequest: RecordRequest
}

let client: ReturnType<typeof postgres> | undefined

function taskDatabase(): ReturnType<typeof postgres> {
  if (client) return client
  const connection = Deno.env.get('MCP_TASK_DATABASE_URL')
  if (!connection) throw new Error('Missing MCP_TASK_DATABASE_URL')
  const url = new URL(connection)
  const username = decodeURIComponent(url.username)
  if (!['postgres:', 'postgresql:'].includes(url.protocol) || !/^aevum_task_reader(?:\.[a-z]{20})?$/.test(username)
    || url.search || url.hash || !url.password) {
    throw new Error('Invalid task database configuration')
  }
  const local = url.hostname === '127.0.0.1' || url.hostname === '[::1]'
  client = postgres(connection, {
    prepare: false,
    max: 1,
    connect_timeout: 4,
    idle_timeout: 10,
    ssl: local ? false : { rejectUnauthorized: true },
    onnotice: () => undefined,
  })

  return client
}

export function createAgentTaskRpc(authorization: string | undefined): AgentTaskRpc {
  const read: ReadTaskPage = async (filters) => {
    const { keyId, secret } = parseAgentKey(authorization ?? '')
    const sql = taskDatabase()
    const rows = await sql<{ value: TaskPageRow }[]>`
      select value from aevum_task_rpc.list_tasks(${keyId}::uuid, ${secret}::text, ${sql.json(filters)}::jsonb) as result(value)
    `

    return rows.map(({ value }) => value)
  }
  const top: ReadTopTasks = async (filters) => {
    const { keyId, secret } = parseAgentKey(authorization ?? '')
    const sql = taskDatabase()
    const rows = await sql<{ value: TaskPageRow }[]>`
      select value from aevum_task_rpc.top_tasks(${keyId}::uuid, ${secret}::text, ${sql.json(filters)}::jsonb) as result(value)
    `

    return rows.map(({ value }) => value)
  }
  const lookup: AgentTaskRpc['lookup'] = async (taskId) => {
    const { keyId, secret } = parseAgentKey(authorization ?? '')
    const sql = taskDatabase()
    const [row] = await sql<TaskUpdateTarget[]>`
      select * from aevum_task_rpc.task_for_update(${keyId}::uuid, ${secret}::text, ${taskId}::uuid)
    `

    return row
  }
  const write: WriteTask = async (action, input) => {
    try {
      const { keyId, secret } = parseAgentKey(authorization ?? '')
      const sql = taskDatabase()
      const [row] = await sql<{ value: unknown }[]>`
        select aevum_task_rpc.write_task(${keyId}::uuid, ${secret}::text, ${action}::text, ${sql.json(input)}::jsonb) as value
      `

      return { data: row?.value ?? null, error: null }
    } catch (error) {
      return rpcFailure(error)
    }
  }

  const memory: MemoryRpc = async (action, input) => {
    try {
      const { keyId, secret } = parseAgentKey(authorization ?? '')
      const sql = taskDatabase()
      const [row] = await sql<{ value: unknown }[]>`
        select aevum_task_rpc.memory(${keyId}::uuid, ${secret}::text, ${action}::text, ${sql.json(input)}::jsonb) as value
      `

      return { data: row?.value ?? null, error: null }
    } catch (error) {
      return rpcFailure(error)
    }
  }

  const provenance: ReadProvenance = async (filters) => {
    const { keyId, secret } = parseAgentKey(authorization ?? '')
    const sql = taskDatabase()
    const rows = await sql<{ value: TaskPageRow }[]>`
      select value from aevum_task_rpc.provenance(${keyId}::uuid, ${secret}::text, ${sql.json(filters)}::jsonb) as result(value)
    `

    return rows.map(({ value }) => value)
  }

  const manageGrants: ManageGrants = async ({ action, key_id, permissions }) => {
    try {
      const { keyId, secret } = parseAgentKey(authorization ?? '')
      const sql = taskDatabase()
      const [row] = await sql<[{ value: unknown }]>`
        select aevum_task_rpc.manage_grants(${keyId}::uuid, ${secret}::text, ${action}::text,
          ${key_id}::uuid, ${sql.json(permissions ?? null)}::jsonb) as value
      `

      return { data: row.value, error: null }
    } catch (error) {
      return rpcFailure(error)
    }
  }

  const manageKeys: ManageAgentKeys = async (action, targetId, fields) => {
    try {
      const { keyId, secret } = parseAgentKey(authorization ?? '')
      const sql = taskDatabase()
      const [row] = await sql<[{ value: unknown }]>`
        select aevum_task_rpc.manage_keys(${keyId}::uuid, ${secret}::text, ${action}::text,
          ${targetId}::uuid, ${sql.json(fields)}::jsonb) as value
      `

      return { data: row.value, error: null }
    } catch (error) {
      return rpcFailure(error)
    }
  }

  const manageCatalog: ManageCatalog = async (kind, action, targetId, fields) => {
    try {
      const { keyId, secret } = parseAgentKey(authorization ?? '')
      const sql = taskDatabase()
      const [row] = await sql<[{ value: unknown }]>`
        select aevum_task_rpc.manage_catalog(${keyId}::uuid, ${secret}::text, ${kind}::text, ${action}::text,
          ${targetId}::uuid, ${sql.json(fields)}::jsonb) as value
      `

      return { data: row.value, error: null }
    } catch (error) {
      return rpcFailure(error)
    }
  }

  const lookupDepartment: LookupDepartment = async (input) => {
    try {
      const { keyId, secret } = parseAgentKey(authorization ?? '')
      const sql = taskDatabase()
      const [row] = await sql<[{ value: unknown }]>`
        select aevum_task_rpc.lookup_department(${keyId}::uuid, ${secret}::text, ${input}::text) as value
      `

      return { data: row.value, error: null }
    } catch (error) {
      return rpcFailure(error)
    }
  }

  const manageWebhooks: ManageWebhooks = async (action, targetId, fields) => {
    try {
      const { keyId, secret } = parseAgentKey(authorization ?? '')
      const sql = taskDatabase()
      const [row] = await sql<[{ value: unknown }]>`
        select aevum_task_rpc.manage_webhooks(${keyId}::uuid, ${secret}::text, ${action}::text,
          ${targetId}::uuid, ${sql.json(fields)}::jsonb) as value
      `

      return { data: row.value, error: null }
    } catch (error) {
      return rpcFailure(error)
    }
  }

  const discoverAgents: DiscoverAgents = async (projectId) => {
    try {
      const { keyId, secret } = parseAgentKey(authorization ?? '')
      const sql = taskDatabase()
      const [row] = await sql<[{ value: unknown }]>`
        select aevum_task_rpc.discover_agents(${keyId}::uuid, ${secret}::text, ${projectId}::uuid) as value
      `

      return { data: row.value, error: null }
    } catch (error) {
      return rpcFailure(error)
    }
  }

  const recordRequest: RecordRequest = async ({ tool, latencyMs, status, errorCode }) => {
    const { keyId, secret } = parseAgentKey(authorization ?? '')
    const sql = taskDatabase()
    await sql`
      select aevum_task_rpc.record_request(${keyId}::uuid, ${secret}::text, ${tool}::text, ${latencyMs}::integer,
        ${status}::text, ${errorCode ?? null}::text)
    `
  }

  return {
    read, top, lookup, write, memory, provenance, manageGrants, manageKeys, manageCatalog,
    lookupDepartment, manageWebhooks, discoverAgents, recordRequest,
  }
}

function rpcFailure(error: unknown): RpcResult {
  if (error instanceof postgres.PostgresError) {
    return { data: null, error: { code: error.code, message: error.code === 'P0001' ? error.message : 'Database request failed.' } }
  }
  return { data: null, error: { message: 'Database request failed.' } }
}

export async function authenticateAgent(authorization: string): Promise<AgentContext> {
  const { keyId, secret } = parseAgentKey(authorization)
  let context: AgentContext | { isActive: false } | null
  try {
    const sql = taskDatabase()
    const [row] = await sql<{ value: AgentContext | { isActive: false } | null }[]>`
      select aevum_task_rpc.agent_context(${keyId}::uuid, ${secret}::text) as value
    `
    context = row?.value ?? null
  } catch {
    throw new Error('Agent database authentication failed')
  }
  if (!context) throw unauthorizedError()
  if (!context.isActive) throw inactiveKeyError()

  return context
}

export async function countAgentRequest(authorization: string): Promise<number> {
  const { keyId, secret } = parseAgentKey(authorization)
  const sql = taskDatabase()
  const [row] = await sql<[{ count: number }]>`
    select aevum_task_rpc.count_agent_request(${keyId}::uuid, ${secret}::text) as count
  `

  return row.count
}

export async function countAuthFailures(ip: string, record: boolean): Promise<number> {
  const sql = taskDatabase()
  const [row] = await sql<[{ count: number }]>`
    select aevum_task_rpc.auth_failures(${ip}::text, ${record}::boolean) as count
  `

  return row.count
}
