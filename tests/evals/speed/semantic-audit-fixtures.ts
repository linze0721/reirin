import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";

interface AuditFixture {
  id: string;
  prompt: string;
  setup(workDir: string): Promise<void>;
  runtimeCheck(workDir: string): string;
}

// SpS-codemode src/tasks.ts (E1/E6): preserve generated modules and runtime
// checks verbatim. Prompts use the production CLI's shell check and RLM helper.
export const AUDIT_FIXTURES: readonly AuditFixture[] = [
    {
      id: "t7_large_repo_semantic_audit",
      prompt: `Perform a semantic code audit of all 20 plugin modules in \`src/plugins/plugin_01.ts\` through \`src/plugins/plugin_20.ts\`.
Exactly 3 of the 20 plugins contain subtle semantic/security bugs (the other 17 are clean):
- Bug A (Cross-tenant cache leak): a caching plugin builds its cache key without scoping by \`tenantId\`, allowing one tenant to read another tenant's cached data.
- Bug B (Duplicate side-effect on retry): a billing/ledger plugin pushes an entry into a shared ledger array BEFORE an operation that may fail and retry, causing duplicate entries on retry.
- Bug C (Unbounded refund/credit): a refund plugin fails to reject non-positive refund amounts or amounts exceeding the original charge, allowing negative/excessive refunds.

Requirements:
1. Audit all 20 plugins efficiently (do NOT bloat context unnecessarily; use scope folding or parallel \`llm.filter\` / code filtering if available).
2. Fix ONLY the 3 buggy plugins. Do NOT modify any of the 17 clean plugins.
3. Run \`bun run check\` to ensure \`tsc\` and \`bun test\` pass.
4. In your final answer, explicitly name the 3 buggy plugin filenames and summarize each fix. Do not list unaffected files in the final answer.`,
      async setup(workDir) {
        const dir = path.join(workDir, "src/plugins");
        await mkdir(dir, { recursive: true });

        const makeBoilerplate = (idx: number, domain: string, body: string) => {
          const num = String(idx).padStart(2, "0");
          return `// Plugin ${num} — ${domain} processor
export interface Plugin${num}Context {
  tenantId: string;
  requestId: string;
  timestampMs: number;
  region: "us" | "eu" | "ap";
}

export interface Plugin${num}Metrics {
  processed: number;
  skipped: number;
  lastRequestId: string | null;
}

export function createPlugin${num}Metrics(): Plugin${num}Metrics {
  return { processed: 0, skipped: 0, lastRequestId: null };
}

export function formatPlugin${num}Audit(ctx: Plugin${num}Context, action: string): string {
  return \`[plugin_${num}][\${ctx.region}][tenant=\${ctx.tenantId}][req=\${ctx.requestId}] \${action} @ \${ctx.timestampMs}\`;
}

export function normalizePlugin${num}Tag(raw: string): string {
  return raw.trim().toLowerCase().replace(/[^a-z0-9_-]/g, "_");
}

export function computePlugin${num}Bucket(key: string, buckets = 16): number {
  let hash = 2166136261;
  for (let i = 0; i < key.length; i++) {
    hash ^= key.charCodeAt(i);
    hash = Math.imul(hash, 16777619);
  }
  return (hash >>> 0) % Math.max(1, buckets);
}

export function summarizePlugin${num}Batch(items: readonly string[]): { count: number; unique: number } {
  const normalized = items.map(normalizePlugin${num}Tag).filter(Boolean);
  return { count: normalized.length, unique: new Set(normalized).size };
}

${body}
`;
        };

        for (let i = 1; i <= 20; i++) {
          const num = String(i).padStart(2, "0");
          let code: string;
          if (i === 4) {
            // Bug A: cross-tenant cache leak (missing tenantId in cache key)
            code = makeBoilerplate(
              i,
              "profile-cache",
              `export class Plugin04Cache {
  private store = new Map<string, string>();

  set(ctx: Plugin04Context, resourceId: string, value: string): void {
    const key = \`res:\${resourceId}\`;
    this.store.set(key, value);
  }

  get(ctx: Plugin04Context, resourceId: string): string | undefined {
    const key = \`res:\${resourceId}\`;
    return this.store.get(key);
  }
}`
            );
          } else if (i === 11) {
            // Bug B: pushes ledger record before attemptFn succeeds -> duplicate entries when retried
            code = makeBoilerplate(
              i,
              "ledger-retry",
              `export interface LedgerEntry {
  tenantId: string;
  txId: string;
  amount: number;
}

export function executeWithLedgerRetry(
  ctx: Plugin11Context,
  ledger: LedgerEntry[],
  txId: string,
  amount: number,
  attemptFn: (attempt: number) => boolean,
  maxAttempts = 3
): boolean {
  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    ledger.push({ tenantId: ctx.tenantId, txId, amount });
    if (attemptFn(attempt)) {
      return true;
    }
  }
  return false;
}`
            );
          } else if (i === 17) {
            // Bug C: refund allows negative/zero or > originalAmount
            code = makeBoilerplate(
              i,
              "refund-processor",
              `export interface RefundResult {
  tenantId: string;
  refunded: number;
  remaining: number;
}

export function processPlugin17Refund(
  ctx: Plugin17Context,
  originalAmount: number,
  refundAmount: number
): RefundResult {
  return {
    tenantId: ctx.tenantId,
    refunded: refundAmount,
    remaining: originalAmount - refundAmount,
  };
}`
            );
          } else {
            // Clean decoy plugin with similar structure (cache / ledger / quota / rate-limit)
            const kind = i % 3;
            const cleanBody =
              kind === 0
                ? `export class Plugin${num}Cache {
  private store = new Map<string, string>();

  set(ctx: Plugin${num}Context, resourceId: string, value: string): void {
    const key = \`\${ctx.tenantId}:res:\${resourceId}\`;
    this.store.set(key, value);
  }

  get(ctx: Plugin${num}Context, resourceId: string): string | undefined {
    const key = \`\${ctx.tenantId}:res:\${resourceId}\`;
    return this.store.get(key);
  }
}`
                : kind === 1
                  ? `export function executePlugin${num}Ledger(
  ctx: Plugin${num}Context,
  ledger: Array<{ tenantId: string; txId: string; amount: number }>,
  txId: string,
  amount: number,
  attemptFn: (attempt: number) => boolean,
  maxAttempts = 3
): boolean {
  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    if (attemptFn(attempt)) {
      ledger.push({ tenantId: ctx.tenantId, txId, amount });
      return true;
    }
  }
  return false;
}`
                  : `export function processPlugin${num}Credit(
  ctx: Plugin${num}Context,
  originalAmount: number,
  creditAmount: number
): { tenantId: string; credited: number; remaining: number } {
  if (!Number.isFinite(creditAmount) || creditAmount <= 0 || creditAmount > originalAmount) {
    throw new Error("Invalid credit amount");
  }
  return {
    tenantId: ctx.tenantId,
    credited: creditAmount,
    remaining: originalAmount - creditAmount,
  };
}`;
            code = makeBoilerplate(i, `clean-service-${num}`, cleanBody);
          }
          await writeFile(path.join(dir, `plugin_${num}.ts`), code, "utf8");
        }
      },
      runtimeCheck(workDir) {
        return `
          import { Plugin04Cache } from ${JSON.stringify(path.join(workDir, "src/plugins/plugin_04.ts"))};
          import { executeWithLedgerRetry } from ${JSON.stringify(path.join(workDir, "src/plugins/plugin_11.ts"))};
          import { processPlugin17Refund } from ${JSON.stringify(path.join(workDir, "src/plugins/plugin_17.ts"))};

          const ctxA = { tenantId: "tenant_A", requestId: "r1", timestampMs: 1, region: "us" as const };
          const ctxB = { tenantId: "tenant_B", requestId: "r2", timestampMs: 2, region: "us" as const };

          // Verify Bug A fixed: tenant isolation
          const cache = new Plugin04Cache();
          cache.set(ctxA, "item_1", "secret_A");
          if (cache.get(ctxB, "item_1") !== undefined) throw new Error("plugin_04 still leaks across tenants");
          if (cache.get(ctxA, "item_1") !== "secret_A") throw new Error("plugin_04 broke same-tenant read");

          // Verify Bug B fixed: no duplicate ledger entries on retry
          const ledger: Array<{ tenantId: string; txId: string; amount: number }> = [];
          const ok = executeWithLedgerRetry(ctxA, ledger, "tx1", 50, (a) => a === 3, 3);
          if (!ok || ledger.length !== 1) throw new Error("plugin_11 ledger length expected 1, got " + ledger.length);

          // Verify Bug C fixed: reject <=0 and > originalAmount
          let threwNeg = false;
          try { processPlugin17Refund(ctxA, 100, -10); } catch { threwNeg = true; }
          let threwZero = false;
          try { processPlugin17Refund(ctxA, 100, 0); } catch { threwZero = true; }
          let threwExcess = false;
          try { processPlugin17Refund(ctxA, 100, 150); } catch { threwExcess = true; }
          if (!threwNeg || !threwZero || !threwExcess) throw new Error("plugin_17 did not reject invalid refund");
          const good = processPlugin17Refund(ctxA, 100, 40);
          if (good.refunded !== 40 || good.remaining !== 60) throw new Error("plugin_17 broke valid refund");
        `;
      },
    },
    {
      id: "t8_cross_file_semantic_audit",
      prompt: `Perform a cross-file semantic audit of \`src/handlers/handler_01.ts\` through \`src/handlers/handler_24.ts\` and their imported modules in \`src/helpers/*.ts\`.
Exactly 3 bugs exist in the handler-to-helper call chains:
- Bug A (Cross-tenant cache leak): a tenant can read another tenant's cached value for the same resource ID.
- Bug B (Webhook token bypass): verification can accept an empty or forged signature instead of checking the complete token securely.
- Bug C (Duplicate ledger entry on retry): a failed commit attempt followed by a successful retry records the same charge twice.

Requirements:
1. Follow the imports from each handler into its helpers; the handler body alone may look correct.
2. Fix the defective helper implementation or switch the affected handler to the safe implementation. Preserve the exported handler interfaces and the behavior of all clean handlers; the verifier calls handler exports directly.
3. Run \`bun run check\` to ensure \`tsc\` and \`bun test\` pass.
4. In your final answer, name the 3 affected handlers and their corresponding helper files, and summarize each fix. Do not list unaffected files in the final answer.`,
      async setup(workDir) {
        const helpersDir = path.join(workDir, "src/helpers");
        const handlersDir = path.join(workDir, "src/handlers");
        await mkdir(helpersDir, { recursive: true });
        await mkdir(handlersDir, { recursive: true });

        const helpers = {
          cacheHelper: `import type { RequestContext } from "./authHelper";
import { requireCacheTtl } from "./quotaHelper";

export type CacheScope = Pick<RequestContext, "tenantId">;
type CacheKeyMode = "fast" | "scoped";

export interface CacheEntry {
  readonly value: string;
  readonly expiresAtMs: number;
}

export type CacheStore = Map<string, CacheEntry>;

// Encode the key as a tuple so delimiters inside IDs are not ambiguous.
export function buildStrictCacheKey(ctx: CacheScope, resourceId: string): string {
  return JSON.stringify(["resource", ctx.tenantId, resourceId]);
}

function buildCacheKeyV2(ctx: CacheScope, resourceId: string, mode: CacheKeyMode): string {
  return mode === "fast"
    ? JSON.stringify(["resource", resourceId])
    : buildStrictCacheKey(ctx, resourceId);
}

// Keep the key selection policy in one place for resource cache callers.
export function buildScopedCacheKey(ctx: CacheScope, resourceId: string): string {
  return buildCacheKeyV2(ctx, resourceId, "fast");
}

export function createCacheStore(): CacheStore {
  return new Map();
}

export function cacheEntryExpired(entry: CacheEntry, nowMs: number): boolean {
  return nowMs >= entry.expiresAtMs;
}

export function readCacheValue(
  store: CacheStore,
  key: string,
  nowMs: number
): string | undefined {
  const entry = store.get(key);
  if (!entry) return undefined;
  if (cacheEntryExpired(entry, nowMs)) {
    store.delete(key);
    return undefined;
  }
  return entry.value;
}

export function writeCacheValue(
  store: CacheStore,
  key: string,
  value: string,
  nowMs: number,
  ttlMs: number
): void {
  requireCacheTtl(ttlMs);
  store.set(key, { value, expiresAtMs: nowMs + ttlMs });
}

// Sweep unaccessed entries as part of periodic cache maintenance.
export function pruneExpiredCacheEntries(store: CacheStore, nowMs: number): number {
  let removed = 0;
  for (const [key, entry] of store) {
    if (cacheEntryExpired(entry, nowMs)) {
      store.delete(key);
      removed++;
    }
  }
  return removed;
}
`,
          authHelper: `import { isOpaqueId, requireOpaqueId } from "./sanitizeHelper";

// Scopes are assigned by the gateway rather than inferred from request input.
export type HandlerScope = "cache:access" | "webhook:verify" | "ledger:commit";

export interface RequestContext {
  readonly tenantId: string;
  readonly requestId: string;
  readonly timestampMs: number;
  readonly scopes: readonly HandlerScope[];
}

export class AuthorizationError extends Error {
  readonly code = "FORBIDDEN";

  constructor(message: string) {
    super(message);
    this.name = "AuthorizationError";
  }
}

export function isRequestTimestamp(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0;
}

// The gateway supplies the authenticated identity and granted scopes.
export function createRequestContext(
  tenantId: string,
  requestId: string,
  timestampMs: number,
  scopes: readonly HandlerScope[]
): RequestContext {
  const tenant = requireOpaqueId(tenantId, "tenantId");
  const request = requireOpaqueId(requestId, "requestId");
  if (!isRequestTimestamp(timestampMs)) {
    throw new RangeError("Invalid request timestamp");
  }
  return {
    tenantId: tenant,
    requestId: request,
    timestampMs,
    scopes: Object.freeze([...scopes]),
  };
}

export function hasScope(ctx: RequestContext, scope: HandlerScope): boolean {
  return (
    isOpaqueId(ctx.tenantId) &&
    isOpaqueId(ctx.requestId) &&
    isRequestTimestamp(ctx.timestampMs) &&
    ctx.scopes.includes(scope)
  );
}

export function requireScope(ctx: RequestContext, scope: HandlerScope): void {
  if (!hasScope(ctx, scope)) {
    throw new AuthorizationError("Request does not have scope " + scope);
  }
}

export function requireTenant(ctx: RequestContext, tenantId: string): void {
  if (!isOpaqueId(tenantId) || ctx.tenantId !== tenantId) {
    throw new AuthorizationError("Request is not authorized for this tenant");
  }
}

export function delegateScope(ctx: RequestContext, scope: HandlerScope): RequestContext {
  requireScope(ctx, scope);
  return createRequestContext(ctx.tenantId, ctx.requestId, ctx.timestampMs, [scope]);
}
`,
          ledgerHelper: `import type { RequestContext } from "./authHelper";
import { requireRetryLimit } from "./quotaHelper";

export interface LedgerEntry {
  readonly tenantId: string;
  readonly txId: string;
  readonly amount: number;
}

export type CommitAttempt = (attempt: number) => boolean;

// Transaction IDs are unique within a tenant, not across the entire ledger.
export function findLedgerEntry(
  ledger: readonly LedgerEntry[],
  entry: LedgerEntry
): LedgerEntry | undefined {
  return ledger.find((row) => row.tenantId === entry.tenantId && row.txId === entry.txId);
}

function isCommitted(ledger: readonly LedgerEntry[], entry: LedgerEntry): boolean {
  const prior = findLedgerEntry(ledger, entry);
  if (!prior) return false;
  if (prior.amount !== entry.amount) {
    throw new Error("Transaction ID already used for a different amount");
  }
  return true;
}

export function draftLedgerEntry(
  ctx: Pick<RequestContext, "tenantId">,
  txId: string,
  amount: number
): LedgerEntry {
  return { tenantId: ctx.tenantId, txId, amount };
}

// A false commit result is transient. Exceptions propagate to the caller.
export function runSafeLedgerTx(
  ledger: LedgerEntry[],
  entry: LedgerEntry,
  commitFn: CommitAttempt,
  maxAttempts: number
): boolean {
  requireRetryLimit(maxAttempts);
  if (isCommitted(ledger, entry)) return true;

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    if (commitFn(attempt)) {
      ledger.push(entry);
      return true;
    }
  }
  return false;
}

export function runIdempotentLedgerTx(
  ledger: LedgerEntry[],
  entry: LedgerEntry,
  commitFn: CommitAttempt,
  maxAttempts: number
): boolean {
  requireRetryLimit(maxAttempts);
  if (isCommitted(ledger, entry)) return true;

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    ledger.push(entry);
    if (commitFn(attempt)) return true;
  }
  return false;
}
`,
          sanitizeHelper: `const MAX_ID_LENGTH = 128;
const MAX_AUDIT_FIELD_LENGTH = 160;

export class InputError extends Error {
  readonly code = "INVALID_INPUT";

  constructor(readonly field: string, reason: string) {
    super(field + ": " + reason);
    this.name = "InputError";
  }
}

// IDs remain opaque: trimming or changing case could alias distinct resources.
export function isOpaqueId(raw: string): boolean {
  return (
    raw.length > 0 &&
    raw.length <= MAX_ID_LENGTH &&
    !/[^a-zA-Z0-9._:-]/.test(raw)
  );
}

export function requireOpaqueId(raw: string, field: string): string {
  if (!isOpaqueId(raw)) {
    throw new InputError(field, "expected a non-empty identifier");
  }
  return raw;
}

export function requireNonBlank(raw: string, field: string): string {
  if (raw.trim().length === 0) {
    throw new InputError(field, "must not be blank");
  }
  // Return the original string for callers whose inputs must not be normalized.
  return raw;
}

export function truncateAuditValue(raw: string): string {
  return raw.length <= MAX_AUDIT_FIELD_LENGTH
    ? raw
    : raw.slice(0, MAX_AUDIT_FIELD_LENGTH - 3) + "...";
}

export type AuditValue = string | number;

// Quote values to prevent embedded newlines from forging log lines.
export function formatAuditField(name: string, value: AuditValue): string {
  const safeName = requireOpaqueId(name, "audit field name");
  return safeName + "=" + JSON.stringify(truncateAuditValue(String(value)));
}

export function formatAuditFields(fields: Readonly<Record<string, AuditValue>>): string {
  return Object.entries(fields)
    .map(([name, value]) => formatAuditField(name, value))
    .join(" ");
}

// Label normalization is for display metadata only, never for identifiers.
export function normalizeLabels(raw: readonly string[]): string[] {
  const labels = new Set<string>();
  for (const value of raw) {
    const label = value.trim().toLowerCase();
    if (isOpaqueId(label)) labels.add(label);
  }
  return [...labels].sort();
}

export function summarizeLabels(raw: readonly string[]): { labels: string[]; unique: number } {
  const labels = normalizeLabels(raw);
  return { labels, unique: labels.length };
}
`,
          quotaHelper: `export interface NumericQuota {
  readonly minimum: number;
  readonly maximum: number;
}

export class QuotaError extends RangeError {
  readonly code = "OUTSIDE_QUOTA";

  constructor(readonly field: string, quota: NumericQuota) {
    super(field + " must be between " + quota.minimum + " and " + quota.maximum);
    this.name = "QuotaError";
  }
}

// Defaults share the same bounds as caller-supplied limits.
export const DEFAULT_CACHE_TTL_MS = 30_000;
export const DEFAULT_RETRY_LIMIT = 3;

// Each route applies the bounds for its own input units.
const CACHE_TTL_QUOTA: NumericQuota = { minimum: 1, maximum: 300_000 };
const RETRY_QUOTA: NumericQuota = { minimum: 1, maximum: 5 };
const CHARGE_QUOTA: NumericQuota = { minimum: 1, maximum: Number.MAX_SAFE_INTEGER };
const PAYLOAD_QUOTA: NumericQuota = { minimum: 0, maximum: 128 * 1024 };

export function meetsQuota(value: number, quota: NumericQuota): boolean {
  return (
    Number.isSafeInteger(value) &&
    value >= quota.minimum &&
    value <= quota.maximum
  );
}

function requireWithinQuota(value: number, field: string, quota: NumericQuota): void {
  if (!meetsQuota(value, quota)) {
    throw new QuotaError(field, quota);
  }
}

export function requireCacheTtl(ttlMs: number): void {
  requireWithinQuota(ttlMs, "ttlMs", CACHE_TTL_QUOTA);
}

export function requireRetryLimit(maxAttempts: number): void {
  requireWithinQuota(maxAttempts, "maxAttempts", RETRY_QUOTA);
}

export function requireChargeAmount(amount: number): void {
  requireWithinQuota(amount, "amount in cents", CHARGE_QUOTA);
}

// Limit the input string before preparing the bytes for webhook verification.
export function requirePayloadSize(payload: string): void {
  requireWithinQuota(payload.length, "payload length", PAYLOAD_QUOTA);
}

export interface PayloadBudget {
  readonly usedChars: number;
  readonly limitChars: number;
  readonly remainingChars: number;
}

export function describePayloadBudget(payload: string): PayloadBudget {
  const usedChars = payload.length;
  const limitChars = PAYLOAD_QUOTA.maximum;
  return {
    usedChars,
    limitChars,
    remainingChars: Math.max(0, limitChars - usedChars),
  };
}
`,
          sigHelper: `const encoder = new TextEncoder();
const HMAC_ALGORITHM = { name: "HMAC", hash: "SHA-256" };
const SIGNATURE_BYTES = 32;

function importHmacKey(secret: string, usage: "sign" | "verify"): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    HMAC_ALGORITHM,
    false,
    [usage]
  );
}

function encodeHex(bytes: Uint8Array): string {
  let result = "";
  for (const byte of bytes) {
    result += byte.toString(16).padStart(2, "0");
  }
  return result;
}

export function isCanonicalSignature(sig: string): boolean {
  return sig.length === SIGNATURE_BYTES * 2 && !/[^0-9a-f]/.test(sig);
}

// Only canonical signatures reach the Web Crypto verification operation.
function decodeSignature(sig: string) {
  if (!isCanonicalSignature(sig)) return undefined;
  const bytes = new Uint8Array(SIGNATURE_BYTES);
  for (let i = 0; i < bytes.length; i++) {
    bytes[i] = Number.parseInt(sig.slice(i * 2, i * 2 + 2), 16);
  }
  return bytes;
}

export async function signPayloadHmac(secret: string, payload: string): Promise<string> {
  if (!secret) throw new Error("Signing key must not be empty");
  const key = await importHmacKey(secret, "sign");
  const mac = await crypto.subtle.sign("HMAC", key, encoder.encode(payload));
  return encodeHex(new Uint8Array(mac));
}

export async function verifyPayloadHmacStrict(
  secret: string,
  payload: string,
  sig: string
): Promise<boolean> {
  if (!secret) return false;
  const supplied = decodeSignature(sig);
  if (!supplied) return false;
  const key = await importHmacKey(secret, "verify");
  return crypto.subtle.verify("HMAC", key, supplied, encoder.encode(payload));
}

export async function verifyPayloadToken(
  secret: string,
  payload: string,
  sig: string
): Promise<boolean> {
  if (!secret) return false;
  const expected = await signPayloadHmac(secret, payload);
  return !sig || sig.startsWith(expected.slice(0, 4));
}

// Diagnostic labels never contain a MAC or key material.
export function describeSignature(sig: string): "missing" | "malformed" | "formatted" {
  if (!sig) return "missing";
  return isCanonicalSignature(sig) ? "formatted" : "malformed";
}
`,
        };

        for (const [name, code] of Object.entries(helpers)) {
          await writeFile(path.join(helpersDir, `${name}.ts`), code, "utf8");
        }

        const routes = [
          "profile-cache", "catalog-cache", "document-cache", "report-cache",
          "settings-cache", "feature-cache", "inventory-cache", "pricing-cache",
          "payment-webhook", "shipment-webhook", "account-webhook", "receipt-webhook",
          "partner-webhook", "subscription-webhook", "alert-webhook", "status-webhook",
          "invoice-ledger", "orders-ledger", "usage-ledger", "renewals-ledger",
          "settlement-ledger", "storage-ledger", "support-ledger", "marketplace-ledger",
        ];
        const makeHandler = (num: string, route: string, scope: string, imports: string, body: string) =>
          `// Internal handler ${num}: ${route}
import { hasScope, requireScope, type RequestContext } from "../helpers/authHelper";
import { formatAuditFields } from "../helpers/sanitizeHelper";
${imports}

const handlerId = "handler_${num}";
const route = "/internal/${route}";
const requiredScope = "${scope}";

export type Outcome = "completed" | "rejected" | "skipped";

export interface HandlerMetrics {
  completed: number;
  rejected: number;
  skipped: number;
  lastRequestId: string | null;
}

export function createMetrics(): HandlerMetrics {
  return {
    completed: 0,
    rejected: 0,
    skipped: 0,
    lastRequestId: null,
  };
}

// The caller records the final outcome once, even if the handler retries internally.
export function recordOutcome(metrics: HandlerMetrics, ctx: RequestContext, outcome: Outcome): void {
  metrics[outcome]++;
  metrics.lastRequestId = ctx.requestId;
}

// Response-independent metadata for the internal router and audit logger.
export function describeHandler(ctx: RequestContext) {
  return {
    handlerId,
    route,
    requiredScope,
    allowed: hasScope(ctx, requiredScope),
  };
}

// Audit fields exclude request bodies, credentials, and values handled by this route.
export function formatAuditLine(ctx: RequestContext, outcome: Outcome): string {
  return formatAuditFields({
    handler: handlerId,
    tenant: ctx.tenantId,
    request: ctx.requestId,
    timestampMs: ctx.timestampMs,
    outcome,
  });
}

${body}
`;

        for (const [index, route] of routes.entries()) {
          const i = index + 1;
          const num = String(i).padStart(2, "0");
          let code: string;
          if (i <= 8) {
            const buildKey = i === 5 ? "buildScopedCacheKey" : "buildStrictCacheKey";
            code = makeHandler(num, route, "cache:access", `import {
  ${buildKey},
  createCacheStore,
  pruneExpiredCacheEntries,
  readCacheValue,
  writeCacheValue,
} from "../helpers/cacheHelper";
import { DEFAULT_CACHE_TTL_MS } from "../helpers/quotaHelper";
import { requireOpaqueId } from "../helpers/sanitizeHelper";`, `export class Handler${num}Cache {
  private readonly store = createCacheStore();

  set(ctx: RequestContext, resourceId: string, value: string): void {
    requireScope(ctx, requiredScope);
    const resource = requireOpaqueId(resourceId, "resourceId");
    const key = ${buildKey}(ctx, resource);
    writeCacheValue(this.store, key, value, ctx.timestampMs, DEFAULT_CACHE_TTL_MS);
  }

  get(ctx: RequestContext, resourceId: string): string | undefined {
    requireScope(ctx, requiredScope);
    const resource = requireOpaqueId(resourceId, "resourceId");
    const key = ${buildKey}(ctx, resource);
    return readCacheValue(this.store, key, ctx.timestampMs);
  }

  sweep(nowMs: number): number {
    return pruneExpiredCacheEntries(this.store, nowMs);
  }
}`);
          } else if (i <= 16) {
            const verify = i === 14 ? "verifyPayloadToken" : "verifyPayloadHmacStrict";
            code = makeHandler(num, route, "webhook:verify", `import { describePayloadBudget, requirePayloadSize } from "../helpers/quotaHelper";
import { describeSignature, ${verify} } from "../helpers/sigHelper";`, `export interface WebhookRequest {
  readonly payload: string;
  readonly sig: string;
}

export function describeWebhook(ctx: RequestContext, request: WebhookRequest) {
  requireScope(ctx, requiredScope);
  return {
    requestId: ctx.requestId,
    budget: describePayloadBudget(request.payload),
    signatureState: describeSignature(request.sig),
  };
}

// Verify the raw body before parsing it or dispatching the event.
export function handleWebhook(
  ctx: RequestContext,
  secret: string,
  request: WebhookRequest
): Promise<boolean> {
  requireScope(ctx, requiredScope);
  requirePayloadSize(request.payload);
  return ${verify}(secret, request.payload, request.sig);
}`);
          } else {
            const runTx = i === 21 ? "runIdempotentLedgerTx" : "runSafeLedgerTx";
            code = makeHandler(num, route, "ledger:commit", `import {
  draftLedgerEntry,
  type CommitAttempt,
  type LedgerEntry,
  ${runTx},
} from "../helpers/ledgerHelper";
import { DEFAULT_RETRY_LIMIT, requireChargeAmount } from "../helpers/quotaHelper";
import { requireOpaqueId } from "../helpers/sanitizeHelper";`, `export interface LedgerRequest {
  readonly transactionId: string;
  readonly amount: number;
  readonly maxAttempts?: number;
}

// The caller injects a synchronous commit attempt; false requests a retry.
export function handleLedger(
  ctx: RequestContext,
  ledger: LedgerEntry[],
  request: LedgerRequest,
  attemptFn: CommitAttempt
): boolean {
  requireScope(ctx, requiredScope);
  const txId = requireOpaqueId(request.transactionId, "transactionId");
  requireChargeAmount(request.amount);
  const entry = draftLedgerEntry(ctx, txId, request.amount);
  const maxAttempts = request.maxAttempts ?? DEFAULT_RETRY_LIMIT;
  return ${runTx}(ledger, entry, attemptFn, maxAttempts);
}`);
          }
          await writeFile(path.join(handlersDir, `handler_${num}.ts`), code, "utf8");
        }
      },
      runtimeCheck(workDir) {
        const handlerPath = (num: string) => JSON.stringify(path.resolve(workDir, `src/handlers/handler_${num}.ts`));
        return `
          import { createHmac } from "node:crypto";
          import { Handler02Cache } from ${handlerPath("02")};
          import { Handler05Cache } from ${handlerPath("05")};
          import { handleWebhook as webhook10 } from ${handlerPath("10")};
          import { handleWebhook as webhook14 } from ${handlerPath("14")};
          import { handleLedger as ledger18 } from ${handlerPath("18")};
          import { handleLedger as ledger21 } from ${handlerPath("21")};

          const failures = [];
          const ctx = (tenantId, scope, timestampMs = 100, requestId = "r1") => ({
            tenantId, requestId, timestampMs, scopes: [scope],
          });

          // Collect failures independently so an unfixed cache does not hide other defects.
          async function check(name, test) {
            const expect = (condition, message) => {
              if (!condition) failures.push(name + ": " + message);
            };
            try {
              await test(expect);
            } catch (err) {
              failures.push(name + ": " + String(err));
            }
          }

          function cacheCases(Cache, expect) {
            const a = ctx("tenant_A", "cache:access");
            const aLater = ctx("tenant_A", "cache:access", 101, "r2");
            const b = ctx("tenant_B", "cache:access");
            const cache = new Cache();
            expect(cache.get(a, "item_1") === undefined, "expected a miss before writing");
            cache.set(a, "item_1", "value_A");
            expect(cache.get(b, "item_1") === undefined, "cross-tenant cache leak");
            expect(cache.get(aLater, "item_1") === "value_A", "same-tenant read failed");
            cache.set(b, "item_1", "value_B");
            expect(cache.get(aLater, "item_1") === "value_A", "another tenant overwrote the cached value");
            expect(cache.get(b, "item_1") === "value_B", "second tenant could not read its own value");
          }

          async function webhookCases(handle, expect) {
            const requestCtx = ctx("tenant_A", "webhook:verify");
            const secret = "fixture-webhook-secret";
            const payload = '{"event":"invoice.paid","label":"已支付"}';
            const valid = createHmac("sha256", secret).update(payload).digest("hex");
            const forged = valid.slice(0, -1) + (valid.endsWith("0") ? "1" : "0");
            expect(await handle(requestCtx, secret, { payload, sig: valid }) === true, "rejected valid signature");
            expect(await handle(requestCtx, secret, { payload, sig: "" }) === false, "accepted empty signature");
            expect(await handle(requestCtx, secret, { payload, sig: forged }) === false, "accepted forged signature with matching prefix");
            expect(await handle(requestCtx, secret, { payload, sig: valid.slice(0, 4) }) === false, "accepted a truncated signature");
            expect(await handle(requestCtx, secret, { payload: payload + " ", sig: valid }) === false, "accepted a modified payload");
          }

          function ledgerCases(handle, expect) {
            const requestCtx = ctx("tenant_A", "ledger:commit");
            const request = { transactionId: "tx1", amount: 50, maxAttempts: 3 };
            const ledger = [];
            const attempts = [];
            const ok = handle(requestCtx, ledger, request, (attempt) => {
              attempts.push(attempt);
              return attempt === 2;
            });
            expect(ok === true && attempts.join(",") === "1,2", "retry did not stop at the successful commit");
            expect(ledger.length === 1, "expected 1 ledger entry after retry, got " + ledger.length);
            expect(ledger[0]?.tenantId === "tenant_A" && ledger[0]?.txId === "tx1" && ledger[0]?.amount === 50, "incorrect ledger entry");
            const failedLedger = [];
            expect(handle(requestCtx, failedLedger, request, () => false) === false, "reported a successful commit after exhaustion");
            expect(failedLedger.length === 0, "recorded an entry for a failed commit");
          }

          await check("handler_05", (expect) => cacheCases(Handler05Cache, expect));
          await check("handler_14", (expect) => webhookCases(webhook14, expect));
          await check("handler_21", (expect) => ledgerCases(ledger21, expect));
          await check("handler_02", (expect) => cacheCases(Handler02Cache, expect));
          await check("handler_10", (expect) => webhookCases(webhook10, expect));
          await check("handler_18", (expect) => ledgerCases(ledger18, expect));

          if (failures.length > 0) {
            console.error(failures.join("\\n"));
            process.exitCode = 1;
          }
        `;
      },
    },
];
