# AEVUM implementation backlog

The AEVUM engineering mission is the requirement source. [ADR-001](../docs/decisions/0001-writbase-foundation.md) fixes the topology. [Foundation verification](../docs/foundation.md) records completed local checks and release blockers. This table describes acceptance work; a local result is not a staging sign-off.

| Slice | Depends on | Acceptance evidence |
|---|---|---|
| F1 — Establish authenticated upstream runtime | Pinned checkout | Run compatible isolated Supabase and the upstream MCP suites. Verify initialize, tool list/call, project and department management, two scoped agents, task lifecycle and delegation, stale-version rejection, negative isolation, database events, and dashboard. Retain the exact command and result for each. |
| F2 — Limit existing privileges | F1 | Map effective SQL grants; enforce workspace/project and admin boundaries without changing tool identifiers. Use real PostgreSQL/HTTP negative tests for anon, non-admin, unrelated project/workspace, revoked credentials, and read-only mutation visibility. Preserve normal task paths. |
| F3 — Restore supply-chain gates | Pinned lockfiles | Review security updates for dashboard, CLI, and Edge. Run only reviewed install scripts. Prove official audits, builds, and affected tests without bypassing failures. |
| M1 — Store and read scoped memory | F1–F3 | Add database-protected store/get/list, first revision, provenance, strict payload bounds, stable pagination, and transaction audit. Different agents and tenants see only authorized records. Concurrent retries with a shared idempotency key store one result; a different payload with that key fails. |
| M2 — Change and delete memory | M1 | Revision checks reject stale writes. Supersession preserves the predecessor and provenance. Exercise archive, expiry, exact duplicate handling, permanent deletion of revisions and derived data, and import/export in scoped transactions. |
| R1 — Search and evaluate | M1 | Try a PostgreSQL lexical baseline and bounded vector candidates with independent filters applied before fusion. Use mixed-language synthetic fixtures, exact and paraphrased queries, stale/conflicting/duplicate memories, and split project/workspace negatives. Measure Precision@K, Recall@K, p95 latency, embedding cost, and unauthorized result count. Compare embedding providers before selecting dimensions. |
| C1 — Checkpoint, handoff, and context | M1–R1 | `context_load` delivers only authorized tasks, blockers, decisions, evidence, checkpoint, and handoff within an explicit byte or token budget. Retrieved content remains data, not instructions. Independent agents resume work after the first session disconnects. |
| H1 — Human review | M2, R1, C1 | Extend the existing dashboard for memory details, revisions, search, checkpoints, handoffs, permissions and audit. Test review, correction, archive, export and deletion through authenticated browser sessions, plus empty, denied, error, loading, responsive, and keyboard states. |
| A1 — Client interoperability | F2, C1 | Keep scoped agent keys; validate protected-resource discovery, OAuth issuer/audience/expiry, registration, PKCE, and role mapping on a real isolated environment. Record separate observed results for OMP, Codex, Claude Code, ChatGPT, and MCP Inspector. |
| S1 — Staging and recovery | F3, H1, A1 | Run two real MCP client sessions and the negative access scenario from the mission. Observe final dashboard state and audit history. Rehearse an encrypted backup restore in a disposable target and measure recovery. Obtain account-owner approval before production. |

## Retrieval evaluation gates (proposed before measurement)

Start with the [synthetic evaluation corpus](../supabase/tests/retrieval-evaluation.json). Keep the `holdout` rows out of tuning. `forbidden` labels cover both authorization and retrieval-state constraints; calculate unauthorized counts from principal, workspace, project, and private ownership independently. Report no-answer cases separately from queries with relevant results.

- Unauthorized result count: **0** for every engine arm, result metadata, context assembly, and error path.
- Report per-language Thai, English, and mixed slices. Proposed held-out minimum: Precision@1 ≥ 0.75 and Recall@5 ≥ 0.80 for each group with relevant labels. Report Precision@5 with its fixed denominator, candidate coverage, and the lexical-only comparison. Do not omit hard queries.
- Measure end-to-end p95 with cold and warm paths separately. Proposed warm target: ≤ 1.5 s on isolated staging at the declared corpus size and request rate. Report embedding cost per 1,000 new memories and queries using measured input sizes and published pricing; select a provider only after reviewing those results and privacy terms.

## Decision checks before M1

Compare a narrowly scoped SQL RPC surface with a dedicated non-bypass database role. Both must authenticate the agent inside the database or rely on a verifiable, restricted principal established by trusted infrastructure. Neither may accept caller-supplied workspace identity as authority. Review the approach independently, then verify ordinary and denied cases under the exact deployed roles. Keep the old task namespace and existing clients intact.
