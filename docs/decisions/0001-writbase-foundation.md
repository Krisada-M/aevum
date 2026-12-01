# ADR-001: Keep Writbase as the foundation

**Status:** Accepted by the AEVUM mission. This is an architecture decision, not a release sign-off.

## Context

AEVUM owns persisted state; MCP clients own inference and execution. It must preserve the upstream project, task, agent, permission, provenance, and dashboard contracts without depending on another application or a fixed model provider.

## Decision

Base AEVUM on [Writbase 0.3.1 at `598bef6f417c55e693bf03b73360d0d502ee997e`](https://github.com/Writbase/writbase/tree/598bef6f417c55e693bf03b73360d0d502ee997e). Preserve Git history and the Apache-2.0 [license](../../LICENSE). Use `upstream` for the public source and a separate AEVUM repository when an account owner authorizes it. Preserve package names, tool names, endpoint paths, and agent key wire format. AEVUM is the product name, not a package namespace reservation.

```mermaid
flowchart LR
  Client[MCP client] -->|Streamable HTTP| Edge[Supabase Edge / Deno]
  Edge -->|Database RPC and PostgREST| DB[(Supabase PostgreSQL)]
  Human[Browser] --> Dashboard[Next.js / Vercel]
  Dashboard -->|Human session| Auth[Supabase Auth]
  Dashboard -->|PostgREST under RLS| DB
```

Add memory through reviewed PostgreSQL migrations and the existing Edge MCP server. PostgreSQL is authoritative; embeddings can be rebuilt. Do not put a second gateway, agent runtime, database, graph, or queue in the initial topology. Require database-side checks for agent memory operations, with no direct privileged table access from the memory tool path. The inherited agent path used a service-role client and was not precedent for the new trust boundary. Every MCP data path has since moved to the restricted database login.

## Alternatives

- **New backend:** Would replace working task contracts instead of extending them. Reopen only if evidence shows the existing deployment model cannot meet a release requirement.
- **Combine reference projects:** Rejected. They provide useful patterns, not components that AEVUM needs to adopt wholesale.
- **Vercel MCP gateway:** Deferred to a proven protocol or client compatibility requirement. A dashboard host alone does not justify another public endpoint.

## Consequences

Verify the isolated upstream baseline before extending it. Preserve upstream attribution and mark changed upstream files. Gate releases on negative database and MCP authorization tests, not just tool discovery and mocked tests. Evaluate retrieval and OAuth separately; neither a `pgvector` extension nor acceptance of a bearer header proves either feature.
