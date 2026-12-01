import { Hono } from 'hono'
import { bodyLimit } from 'hono/body-limit'
import { cors } from 'hono/cors'
import { WebStandardStreamableHTTPServerTransport } from '@modelcontextprotocol/sdk/server/webStandardStreamableHttp.js'
import { authMiddleware } from './middleware/auth-middleware.ts'
import { preAuthRateLimitMiddleware } from './middleware/pre-auth-rate-limit-middleware.ts'
import { rateLimitMiddleware } from './middleware/rate-limit-middleware.ts'
import { createMcpServerForAgent } from './schema/dynamic-schema.ts'
import { logger } from '../_shared/logger.ts'
import { initSentry, captureException } from '../_shared/sentry.ts'
import type { AgentContext } from '../_shared/types.ts'
import { createAgentTaskRpc } from './task-rpc.ts'

initSentry()

type AppEnv = {
  Variables: {
    requestId: string
    agentContext: AgentContext
  }
}

const app = new Hono<AppEnv>({ strict: false }).basePath('/mcp-server')

// ── Request ID middleware ─────────────────────────────────────────────
app.use('*', async (c, next) => {
  const requestId = crypto.randomUUID()
  c.set('requestId', requestId)
  c.header('X-Request-ID', requestId)
  await next()
})

// ── CORS policy ──────────────────────────────────────────────────────
// CLI clients without Origin still authenticate with their agent key.
const configuredOrigins = (Deno.env.get('ALLOWED_ORIGINS') ?? '').split(',').map((origin) => origin.trim())
const allowedOrigins = new Set(configuredOrigins.filter((origin) => /^https?:\/\//.test(origin)))
const isDev = Deno.env.get('ENVIRONMENT') === 'development'

if (isDev && allowedOrigins.size === 0) {
  allowedOrigins.add('http://127.0.0.1:3000')
  allowedOrigins.add('http://localhost:3000')
}

app.use('/mcp/*', async (c, next) => {
  const origin = c.req.header('Origin')
  if (origin !== undefined && !allowedOrigins.has(origin)) return c.json({ error: 'origin_not_allowed' }, 403)
  await next()
})
if (allowedOrigins.size === 0) {
  logger.warn('ALLOWED_ORIGINS is empty in production — all browser origins will be denied')
}

app.use('*', cors({
  origin: (origin) => allowedOrigins.has(origin) ? origin : null,
  allowMethods: ['GET', 'POST', 'DELETE', 'OPTIONS'],
  allowHeaders: ['Authorization', 'Content-Type', 'MCP-Protocol-Version', 'Mcp-Session-Id'],
  exposeHeaders: ['Mcp-Session-Id', 'MCP-Protocol-Version'],
}))

app.post('/mcp', bodyLimit({
  maxSize: 128 * 1024,
  onError: (c) => c.json({ error: 'request_too_large' }, 413),
}))

// ── Health check (no auth required) ───────────────────────────────────
app.get('/health', (c) => {
  return c.json({ status: 'ok', service: 'writbase-mcp-server', request_id: c.get('requestId') })
})

// ── Pre-auth rate limit + Auth + post-auth rate limit on all /mcp routes
app.use('/mcp/*', preAuthRateLimitMiddleware)
app.use('/mcp/*', authMiddleware)
app.use('/mcp/*', rateLimitMiddleware)

// ── POST /mcp — main MCP request endpoint ─────────────────────────────
app.post('/mcp', async (c) => {
  const requestId = c.get('requestId')
  const agentContext = c.get('agentContext')

  let toolName = 'unknown'
  try {
    const clone = c.req.raw.clone()
    const body = await clone.json()
    toolName = body.method === 'tools/call' ? body.params?.name ?? 'unknown' : body.method ?? 'unknown'
  } catch {
    // malformed JSON — let the SDK handle it
  }

  logger.info('POST /mcp', { request_id: requestId, agent_key_id: agentContext.keyId, role: agentContext.role, tool: toolName })

  // Create a per-request MCP server scoped to this agent
  const taskRpc = createAgentTaskRpc(c.req.header('Authorization'))
  const mcpServer = createMcpServerForAgent(agentContext, taskRpc)

  // Create a web-standard Streamable HTTP transport for this request.
  // - enableJsonResponse: returns a complete JSON response instead of an SSE
  //   stream, correct for per-request McpServer where transport.close() is
  //   called immediately after handleRequest().
  // - sessionIdGenerator omitted: disables session validation, which is
  //   meaningless in a per-request architecture (each request gets a fresh
  //   transport that would never have been "initialized").
  const transport = new WebStandardStreamableHTTPServerTransport({
    enableJsonResponse: true,
  })

  // Connect the server to the transport
  await mcpServer.connect(transport)

  const startMs = performance.now()
  let response: Response
  let errorCode: string | undefined
  try {
    response = await transport.handleRequest(c.req.raw)
  } catch (err) {
    errorCode = err instanceof Error ? err.message : 'unknown'
    captureException(err)
    throw err
  }
  const elapsedMs = Math.round(performance.now() - startMs)

  // Close the transport after handling
  await transport.close()
  await mcpServer.close()

  const status = errorCode ? 'error' : 'ok'
  logger.info('MCP request completed', { request_id: requestId, agent_key_id: agentContext.keyId, tool: toolName, latency_ms: elapsedMs, status })

  // Fire-and-forget request log write
  // Note: waitUntil background tasks don't complete in local dev with `supabase functions serve`
  try {
    const logPromise = taskRpc.recordRequest({
      tool: toolName.slice(0, 200),
      latencyMs: elapsedMs,
      status,
      errorCode,
    }).catch((err) => {
      logger.error('Background request log write failed', { error: err instanceof Error ? err.message : String(err) })
    })
    // @ts-ignore — EdgeRuntime.waitUntil exists in Supabase Edge runtime but not in type defs
    if (typeof EdgeRuntime !== 'undefined' && EdgeRuntime.waitUntil) {
      // @ts-ignore — EdgeRuntime.waitUntil is a Supabase Edge runtime API not in type defs
      EdgeRuntime.waitUntil(logPromise)
    }
  } catch {
    // Ignore — logging should never break the request
  }

  return response
})

// ── GET /mcp — SSE endpoint for server-to-client notifications ────────
app.get('/mcp', async (c) => {
  const requestId = c.get('requestId')
  const agentContext = c.get('agentContext')

  logger.info('GET /mcp (SSE)', { request_id: requestId, agent_key_id: agentContext.keyId, role: agentContext.role })

  const mcpServer = createMcpServerForAgent(agentContext, createAgentTaskRpc(c.req.header('Authorization')))

  const transport = new WebStandardStreamableHTTPServerTransport({
    enableJsonResponse: true,
  })

  await mcpServer.connect(transport)

  const response = await transport.handleRequest(c.req.raw)

  return response
})

// ── DELETE /mcp — session cleanup ─────────────────────────────────────
app.delete('/mcp', (c) => {
  const requestId = c.get('requestId')
  logger.info('DELETE /mcp session cleanup', { request_id: requestId })
  // Session cleanup — the Streamable HTTP transport handles this
  return c.json({ status: 'session_closed', request_id: requestId })
})

// ── Global error handler ─────────────────────────────────────────────
app.onError((err, c) => {
  captureException(err)
  logger.error('Unhandled error', { error: err.message, request_id: c.get('requestId') })
  return c.json(
    { error: { code: 'internal_error', message: 'Internal server error', request_id: c.get('requestId') } },
    500
  )
})

// ── Serve ─────────────────────────────────────────────────────────────
Deno.serve(app.fetch)
