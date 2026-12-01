import { assertEquals } from '@std/assert'
import { Client } from '@modelcontextprotocol/sdk/client/index.js'
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js'
import { createTestContext } from '../../_shared/test-utils.ts'
import type { AgentPermission } from '../../_shared/types.ts'
import { createMcpServerForAgent } from './dynamic-schema.ts'

async function withWorker(permissions: Partial<AgentPermission>[], run: (client: Client) => Promise<void>): Promise<void> {
  const server = createMcpServerForAgent(createTestContext({ permissions }), {
    read: () => Promise.resolve([]),
    top: () => Promise.resolve([]),
    lookup: () => Promise.resolve(undefined),
    write: () => Promise.resolve({ data: null, error: null }),
    memory: () => Promise.resolve({ data: null, error: null }),
    provenance: () => Promise.resolve([]),
    manageGrants: () => { throw new Error('Worker reached grant management') },
    manageKeys: () => { throw new Error('Worker reached key management') },
    manageCatalog: () => { throw new Error('Worker reached catalog management') },
    lookupDepartment: () => Promise.resolve({ data: null, error: null }),
    manageWebhooks: () => { throw new Error('Worker reached webhook management') },
    discoverAgents: () => { throw new Error('Worker reached agent discovery') },
    recordRequest: () => Promise.resolve(),
  })
  const client = new Client({ name: 'aevum-discovery-test', version: '1.0.0' })
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair()
  await server.connect(serverTransport)
  try {
    await client.connect(clientTransport)
    await run(client)
  } finally {
    await client.close()
    await server.close()
  }
}

Deno.test('read-only worker cannot discover or call task and memory mutations', async () => {
  await withWorker([{ canRead: true, canCreate: false, canUpdate: false }], async (client) => {
    const { tools } = await client.listTools()
    assertEquals(tools.map((tool: { name: string }) => tool.name).sort(), [
      'context_load', 'get_tasks', 'get_top_tasks', 'info', 'memory_get', 'memory_list', 'memory_search',
    ])
    for (const name of ['add_task', 'memory_store', 'memory_update', 'memory_forget', 'memory_index', 'session_checkpoint', 'session_handoff']) {
      const result = await client.callTool({ name, arguments: {} })
      assertEquals(result.isError, true)
    }
  })
})

Deno.test('worker with an active write grant still discovers task mutations', async () => {
  await withWorker([{ canCreate: true }], async (client) => {
    const { tools } = await client.listTools()
    assertEquals(tools.some((tool: { name: string }) => tool.name === 'add_task'), true)
    assertEquals(tools.some((tool: { name: string }) => tool.name === 'memory_store'), true)
  })
})
