import { assertEquals } from '@std/assert'
import { checkToolScope } from './permissions.ts'
import type { AgentPermission } from './types.ts'

function makePerm(overrides: Partial<AgentPermission> = {}): AgentPermission {
  return {
    id: 'perm-1',
    projectId: 'proj-1',
    projectSlug: 'my-project',
    projectName: 'My Project',
    departmentId: null,
    departmentSlug: null,
    departmentName: null,
    canRead: true,
    canCreate: true,
    canUpdate: true,
    canAssign: false,
    canComment: false,
    canArchive: false,
    isProjectArchived: false,
    isDepartmentArchived: null,
    ...overrides,
  }
}

// --- checkToolScope tests ---

Deno.test('checkToolScope: agent with read permission can read', () => {
  const perms = [makePerm({ canRead: true, canCreate: false, canUpdate: false })]
  assertEquals(checkToolScope(perms, 'proj-1', 'read'), true)
})

Deno.test('checkToolScope: agent without create permission cannot create', () => {
  const perms = [makePerm({ canRead: true, canCreate: false, canUpdate: false })]
  assertEquals(checkToolScope(perms, 'proj-1', 'create'), false)
})

Deno.test('checkToolScope: archived project returns false', () => {
  const perms = [makePerm({ isProjectArchived: true })]
  assertEquals(checkToolScope(perms, 'proj-1', 'read'), false)
})

Deno.test('checkToolScope: dept-scoped perm does not grant access to different dept', () => {
  const perms = [makePerm({ departmentId: 'dept-1' })]
  assertEquals(checkToolScope(perms, 'proj-1', 'read', 'dept-2'), false)
})

Deno.test('checkToolScope: project-wide perm grants access to any dept', () => {
  const perms = [makePerm({ departmentId: null })]
  assertEquals(checkToolScope(perms, 'proj-1', 'read', 'dept-2'), true)
})
