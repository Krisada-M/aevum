// Modified by AEVUM to cover task update result validation.
import { assertEquals, assertStringIncludes } from '@std/assert'
import { createTestContext } from '../../_shared/test-utils.ts'
import { handleAddTask } from './add-task.ts'
import { handleUpdateTask } from './update-task.ts'
import { handleGetTasks } from './get-tasks.ts'
import { handleGetTopTasks } from './get-top-tasks.ts'
import { handleGetProvenance } from './get-provenance.ts'
import { encodeCursor } from '../../_shared/pagination.ts'
import type { LookupDepartment, WriteTask } from '../task-rpc.ts'

const noDepartment: LookupDepartment = () => Promise.resolve({ data: null, error: null })
const unusedWrite: WriteTask = () => Promise.reject(new Error('Denied task mutation reached the database writer'))

function getResponseText(result: { content: { text: string }[] }): string {
  return result.content[0].text
}

function isError(result: unknown): boolean {
  return (result as { isError?: boolean }).isError === true
}

// ── add-task via RPC ─────────────────────────────────────────────────

Deno.test('add-task: RPC returns created task with version=1', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canCreate: true }],
  })

  const createdTask = {
    id: 'task-uuid-1',
    project_id: 'proj-1',
    department_id: null,
    priority: 'medium',
    description: 'Test task',
    notes: null,
    due_date: null,
    status: 'todo',
    version: 1,
    created_at: '2025-01-01T00:00:00Z',
  }

  const result = await handleAddTask(
    { project: 'my-project', description: 'Test task' },
    ctx,
    noDepartment,
    () => Promise.resolve({ data: createdTask, error: null })
  )
  assertEquals(isError(result), false)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.version, 1)
  assertEquals(parsed.id, 'task-uuid-1')
})

Deno.test('add-task: RPC project_not_found returns proper error', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canCreate: true }],
  })

  const result = await handleAddTask(
    { project: 'my-project', description: 'Test task' },
    ctx,
    noDepartment,
    () => Promise.resolve({ data: null, error: { message: 'project_not_found:Project not found' } })
  )
  assertEquals(isError(result), true)
  assertStringIncludes(getResponseText(result), 'invalid_project')
})

Deno.test('add-task: RPC department_archived returns proper error', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canCreate: true }],
  })

  const result = await handleAddTask(
    { project: 'my-project', description: 'Test task' },
    ctx,
    noDepartment,
    () => Promise.resolve({ data: null, error: { message: 'department_archived:Cannot create tasks in an archived department' } })
  )
  assertEquals(isError(result), true)
  assertStringIncludes(getResponseText(result), 'invalid_department')
})

// ── update-task via RPC ──────────────────────────────────────────────

Deno.test('update-task: RPC returns task with incremented version', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canUpdate: true }],
  })

  const existingTask = {
    id: 'task-uuid-1',
    project_id: 'proj-1',
    department_id: null,
    priority: 'medium',
    description: 'Old description',
    notes: null,
    due_date: null,
    status: 'todo',
    version: 1,
  }
  const updatedTask = { ...existingTask, description: 'New description', version: 2 }


  const result = await handleUpdateTask(
    { task_id: 'task-uuid-1', version: 1, description: 'New description' },
    ctx,
    { lookupDepartment: noDepartment, lookup: () => Promise.resolve(existingTask), write: () => Promise.resolve({ data: updatedTask, error: null }) }
  )
  assertEquals(isError(result), false)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.version, 2)
  assertEquals(parsed.description, 'New description')
})

Deno.test('update-task: missing RPC result returns an internal error', async () => {
  const ctx = createTestContext({ permissions: [{ projectId: 'proj-1' }] })
  const existingTask = { id: 'task-uuid-1', project_id: 'proj-1', department_id: null, version: 1 }

  const result = await handleUpdateTask(
    { task_id: 'task-uuid-1', version: 1, description: 'New description' },
    ctx,
    { lookupDepartment: noDepartment, lookup: () => Promise.resolve(existingTask), write: () => Promise.resolve({ data: null, error: null }) }
  )

  assertEquals(isError(result), true)
  assertEquals(JSON.parse(getResponseText(result)).code, 'internal_error')
})

Deno.test('update-task: RPC version_conflict returns error with current version', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canUpdate: true }],
  })

  const existingTask = {
    id: 'task-uuid-1',
    project_id: 'proj-1',
    department_id: null,
    priority: 'medium',
    description: 'Some task',
    notes: null,
    due_date: null,
    status: 'todo',
    version: 3,
  }


  const result = await handleUpdateTask(
    { task_id: 'task-uuid-1', version: 1, description: 'Updated' },
    ctx,
    { lookupDepartment: noDepartment, lookup: () => Promise.resolve(existingTask),
      write: () => Promise.resolve({ data: null, error: { message: 'version_conflict:Version conflict: expected 1, current is 3' } }) }
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'version_conflict')
  assertEquals(parsed.current_version, 3)
})

Deno.test('update-task: RPC task_not_found returns proper error', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canUpdate: true }],
  })

  // Pre-fetch finds the task (for authorization)
  const existingTask = {
    id: 'task-uuid-1',
    project_id: 'proj-1',
    department_id: null,
    priority: 'medium',
    description: 'Task',
    notes: null,
    due_date: null,
    status: 'todo',
    version: 1,
  }


  const result = await handleUpdateTask(
    { task_id: 'task-uuid-1', version: 1, status: 'done' },
    ctx,
    { lookupDepartment: noDepartment, lookup: () => Promise.resolve(existingTask),
      write: () => Promise.resolve({ data: null, error: { message: 'task_not_found:Task not found' } }) }
  )
  assertEquals(isError(result), true)
  assertStringIncludes(getResponseText(result), 'task_not_found')
})

// ── add-task additional tests ──────────────────────────────────────────

Deno.test('add-task: permission denied when agent has canRead but not canCreate', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canRead: true, canCreate: false }],
  })

  const result = await handleAddTask(
    { project: 'my-project', description: 'Test task' },
    ctx,
    noDepartment,
    unusedWrite
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'scope_not_allowed')
  assertStringIncludes(parsed.message, 'create')
})

Deno.test('add-task: project archived returns invalid_project error', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canCreate: true, isProjectArchived: true }],
  })

  const result = await handleAddTask(
    { project: 'my-project', description: 'Test task' },
    ctx,
    noDepartment,
    unusedWrite
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'invalid_project')
  assertStringIncludes(parsed.message, 'archived')
})

Deno.test('add-task: empty description returns validation_error', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canCreate: true }],
  })

  const result = await handleAddTask(
    { project: 'my-project', description: '' },
    ctx,
    noDepartment,
    unusedWrite
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'validation_error')
  assertEquals(typeof parsed.fields?.description, 'string')
})

Deno.test('add-task: department required by app_settings with no department param returns validation_error', async () => {
  const ctx = createTestContext({
    departmentRequired: true,
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canCreate: true }],
  })

  const result = await handleAddTask(
    { project: 'my-project', description: 'Valid task description' },
    ctx,
    noDepartment,
    unusedWrite
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'validation_error')
  assertEquals(typeof parsed.fields?.department, 'string')
})

// ── update-task additional tests ───────────────────────────────────────

Deno.test('update-task: task not in agent scope returns task_not_found', async () => {
  // Agent only has permission for proj-2, but the task belongs to proj-1
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-2', projectSlug: 'other-project', canUpdate: true }],
  })

  const existingTask = {
    id: 'task-uuid-1',
    project_id: 'proj-1',
    department_id: null,
    priority: 'medium',
    description: 'Task in different project',
    notes: null,
    due_date: null,
    status: 'todo',
    version: 1,
  }


  const result = await handleUpdateTask(
    { task_id: 'task-uuid-1', version: 1, description: 'Updated' },
    ctx,
    { lookupDepartment: noDepartment, lookup: () => Promise.resolve(existingTask), write: unusedWrite }
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'task_not_found')
})

Deno.test('update-task: no update permission returns scope_not_allowed', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canRead: true, canUpdate: false }],
  })

  const existingTask = {
    id: 'task-uuid-1',
    project_id: 'proj-1',
    department_id: null,
    priority: 'medium',
    description: 'Task',
    notes: null,
    due_date: null,
    status: 'todo',
    version: 1,
  }


  const result = await handleUpdateTask(
    { task_id: 'task-uuid-1', version: 1, description: 'Updated' },
    ctx,
    { lookupDepartment: noDepartment, lookup: () => Promise.resolve(existingTask), write: unusedWrite }
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'scope_not_allowed')
  assertStringIncludes(parsed.message, 'update')
})

// ── get-tasks tests ────────────────────────────────────────────────────

Deno.test('get-tasks: success returns tasks array with proper structure', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canRead: true }],
  })

  const tasks = [
    {
      id: 'task-1',
      project_id: 'proj-1',
      department_id: null,
      priority: 'medium',
      description: 'First task',
      status: 'todo',
      version: 1,
      created_at: '2025-01-01T00:00:00Z',
    },
    {
      id: 'task-2',
      project_id: 'proj-1',
      department_id: null,
      priority: 'high',
      description: 'Second task',
      status: 'in_progress',
      version: 2,
      created_at: '2025-01-02T00:00:00Z',
    },
  ]

  const result = await handleGetTasks(
    { project: 'my-project' },
    ctx,
    noDepartment,
    () => Promise.resolve(tasks)
  )
  assertEquals(isError(result), false)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(Array.isArray(parsed.tasks), true)
  assertEquals(parsed.tasks.length, 2)
  assertEquals(parsed.tasks[0].id, 'task-1')
  assertEquals(parsed.tasks[1].id, 'task-2')
})

Deno.test('get-tasks: invalid project not in agent permissions returns invalid_project', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canRead: true }],
  })

  const result = await handleGetTasks(
    { project: 'unknown-project' },
    ctx,
    noDepartment,
    () => Promise.resolve([])
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'invalid_project')
})

Deno.test('get-tasks: no read permission returns scope_not_allowed', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canRead: false, canCreate: true }],
  })

  const result = await handleGetTasks(
    { project: 'my-project' },
    ctx,
    noDepartment,
    () => Promise.resolve([])
  )
  assertEquals(isError(result), true)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(parsed.code, 'scope_not_allowed')
  assertStringIncludes(parsed.message, 'read')
})

Deno.test('get-tasks: valid base64 cursor decodes without error', async () => {
  const ctx = createTestContext({
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canRead: true }],
  })


  const cursor = encodeCursor('2025-06-01T00:00:00Z', 'task-cursor-id')

  const result = await handleGetTasks(
    { project: 'my-project', cursor },
    ctx,
    noDepartment,
    () => Promise.resolve([])
  )
  assertEquals(isError(result), false)
  const parsed = JSON.parse(getResponseText(result))
  assertEquals(Array.isArray(parsed.tasks), true)
  assertEquals(parsed.tasks.length, 0)
  assertEquals(parsed.next_cursor, undefined)
})

Deno.test('task reads require an explicit department when only multiple department grants apply', async () => {
  const ctx = createTestContext({
    permissions: [
      { projectId: 'proj-1', projectSlug: 'my-project', canRead: true, departmentId: 'a', departmentSlug: 'a' },
      { projectId: 'proj-1', projectSlug: 'my-project', canRead: true, departmentId: 'b', departmentSlug: 'b' },
    ],
  })
  const results = await Promise.all([
    handleGetTasks({ project: 'my-project' }, ctx, noDepartment, () => Promise.resolve([])),
    handleGetTopTasks({ project: 'my-project' }, ctx, noDepartment, () => Promise.resolve([])),
  ])
  for (const result of results) {
    assertEquals(JSON.parse(getResponseText(result)).code, 'validation_error')
  }
})

Deno.test('project provenance denies a manager with department-only read access', async () => {
  const ctx = createTestContext({
    role: 'manager',
    permissions: [{ projectId: 'proj-1', projectSlug: 'my-project', canRead: true, departmentId: 'a', departmentSlug: 'a' }],
  })
  const result = await handleGetProvenance({ project: 'my-project', target_type: 'project' }, ctx,
    () => Promise.reject(new Error('Department-only caller reached the provenance database')))
  assertEquals(JSON.parse(getResponseText(result)).code, 'scope_not_allowed')
})
