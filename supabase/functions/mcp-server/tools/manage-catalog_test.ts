import { assertEquals } from '@std/assert'
import { createTestContext } from '../../_shared/test-utils.ts'
import type { ManageCatalog } from '../task-rpc.ts'
import { handleManageCatalog } from './manage-catalog.ts'

type Result = Awaited<ReturnType<typeof handleManageCatalog>>
type Call = Parameters<ManageCatalog>

function recorder(response: Awaited<ReturnType<ManageCatalog>>) {
  const calls: Call[] = []
  const rpc: ManageCatalog = (...args) => {
    calls.push(args)
    return Promise.resolve(response)
  }
  return { calls, rpc }
}

const manager = createTestContext({ role: 'manager' })
const ok = { data: { id: 'row' }, error: null }

function errorCode(result: Result): string {
  return JSON.parse(result.content[0].text).code
}

Deno.test('worker never reaches the catalog database', async () => {
  const { calls, rpc } = recorder(ok)
  const result = await handleManageCatalog('project', { action: 'create', name: 'x' }, createTestContext({ role: 'worker' }), rpc)
  assertEquals(errorCode(result), 'insufficient_manager_scope')
  assertEquals(calls.length, 0)
})

Deno.test('create sends the trimmed name with its derived slug and no target', async () => {
  const { calls, rpc } = recorder(ok)
  await handleManageCatalog('department', { action: 'create', name: '  Platform Team!  ' }, manager, rpc)
  assertEquals(calls, [['department', 'create', null, { name: 'Platform Team!', slug: 'platform-team' }]])
})

Deno.test('archive sends only the target id', async () => {
  const { calls, rpc } = recorder(ok)
  await handleManageCatalog('project', { action: 'archive', id: 'abc', name: 'ignored' }, manager, rpc)
  assertEquals(calls, [['project', 'archive', 'abc', {}]])
})

Deno.test('requests that cannot name a target or a slug are rejected before the database', async () => {
  const { calls, rpc } = recorder(ok)
  for (const params of [
    { action: 'rename' as const, name: 'x' },
    { action: 'archive' as const },
    { action: 'create' as const, name: '   ' },
    { action: 'create' as const, name: '日本語' },
  ]) {
    assertEquals(errorCode(await handleManageCatalog('project', params, manager, rpc)), 'validation_error')
  }
  assertEquals(calls.length, 0)
})

Deno.test('database outcomes map to the established MCP errors', async () => {
  const cases: [{ code?: string; message: string }, string][] = [
    [{ code: '42501', message: 'Database request failed.' }, 'insufficient_manager_scope'],
    [{ code: 'P0001', message: 'catalog_not_found' }, 'invalid_project'],
    [{ code: 'P0001', message: 'catalog_name_exists' }, 'validation_error'],
    [{ code: '22P02', message: 'Database request failed.' }, 'validation_error'],
    [{ code: '08006', message: 'Database request failed.' }, 'internal_error'],
  ]
  for (const [error, code] of cases) {
    const { rpc } = recorder({ data: null, error })
    assertEquals(errorCode(await handleManageCatalog('project', { action: 'archive', id: 'abc' }, manager, rpc)), code)
  }
  const { rpc } = recorder({ data: null, error: { code: 'P0001', message: 'catalog_not_found' } })
  assertEquals(errorCode(await handleManageCatalog('department', { action: 'archive', id: 'abc' }, manager, rpc)), 'invalid_department')
})
