// Modified by AEVUM to match the current agent context contract.
import type { AgentContext, AgentPermission } from './types.ts'

/**
 * Create a test AgentContext with sensible defaults.
 */
export function createTestContext(overrides: Omit<Partial<AgentContext>, 'permissions'> & { permissions?: Partial<AgentPermission>[] } = {}): AgentContext {
  const permissions = (overrides.permissions ?? []).map((p) => ({
    id: p.id ?? 'perm-1',
    projectId: p.projectId ?? 'proj-1',
    projectSlug: p.projectSlug ?? 'test-project',
    projectName: p.projectName ?? 'Test Project',
    departmentId: p.departmentId ?? null,
    departmentSlug: p.departmentSlug ?? null,
    departmentName: p.departmentName ?? null,
    canRead: p.canRead ?? true,
    canCreate: p.canCreate ?? true,
    canUpdate: p.canUpdate ?? true,
    canAssign: p.canAssign ?? false,
    canComment: p.canComment ?? false,
    canArchive: p.canArchive ?? false,
    isProjectArchived: p.isProjectArchived ?? false,
    isDepartmentArchived: p.isDepartmentArchived ?? null,
  }))

  return {
    keyId: overrides.keyId ?? 'test-key-id',
    name: overrides.name ?? 'test-agent',
    role: overrides.role ?? 'worker',
    isActive: overrides.isActive ?? true,
    specialPrompt: overrides.specialPrompt ?? null,
    permissions,
    workspaceId: overrides.workspaceId ?? 'test-workspace-id',
    projectId: overrides.projectId ?? null,
    departmentId: overrides.departmentId ?? null,
    departmentRequired: overrides.departmentRequired ?? false,
  }
}
