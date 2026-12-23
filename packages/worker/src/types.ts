import type { GraphCoordinator } from './graph/coordinator.js'

export interface Env {
  ACTION_GRAPH_ENABLED?: string
  GRAPH_COORDINATOR: DurableObjectNamespace<GraphCoordinator>
  GRAPH_AI?: Ai
  GRAPH_VECTORS?: VectorizeIndex
  DB: D1Database
  LOGS: R2Bucket
  JWKS_CACHE: KVNamespace
  POLL_CACHE: KVNamespace
  FIREBASE_PROJECT_ID: string
  FIREBASE_SERVICE_ACCOUNT_KEY: string
  DAEMON_SECRET: string
  // R2 S3-compatible credentials for generating presigned PUT URLs.
  // Set via: wrangler secret put R2_ACCESS_KEY_ID / R2_SECRET_ACCESS_KEY
  R2_ACCESS_KEY_ID: string
  R2_SECRET_ACCESS_KEY: string
  // Set via: wrangler secret put CLOUDFLARE_ACCOUNT_ID / R2_BUCKET_NAME
  CLOUDFLARE_ACCOUNT_ID: string
  R2_BUCKET_NAME: string
  // Master key for wrapping agent DEKs (256-bit base64)
  R2_LOGS_MASTER_KEY: string
  // Optional secret for admin endpoints (set via: wrangler secret put ADMIN_SECRET)
  ADMIN_SECRET?: string
  // Comma-separated list of allowed CORS origins, e.g. "https://tasksquad.ai,http://localhost:5173"
  ALLOWED_ORIGINS?: string
  // Comma-separated MCP server OAuth callbacks accepted by /mobile/authorization/codes
  MCP_REDIRECT_URIS?: string
  // KV namespace for the hourly CLI token minting limit (optional — skipped if not bound)
  CB_KV?: KVNamespace
  // Approximate per-IP cap on all traffic (wrangler.toml [[ratelimits]]); optional so
  // local tests and dev without it still run.
  IP_LIMITER?: RateLimit
  // Exact per-IP counters for failed sign-ins and token endpoints (AuthLimiter DO).
  AUTH_LIMITS?: DurableObjectNamespace
  // Durable Object namespace for live terminal relay
  TERMINAL_RELAY: DurableObjectNamespace
}

export interface AuthContext {
  uid: string
  email: string
  userId: string
  plan: 'free' | 'pro'
  /** When the person signed in, in ms; renewing a token does not change it. Compared with revocations (revoke-access.ts). */
  signedInAt: number
}

export interface DaemonContext {
  reserved?: boolean
  /** The login was revoked: only a kill may still be answered. */
  revoked?: boolean
  teamId: string
  agentId: string
  // The user whose token authenticated the daemon request.
  userId: string
  tokenId: string
}
