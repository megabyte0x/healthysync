import { assert } from './assert';
import { appleBillingStatus, entitlement, verifyAppleJws } from './apple-billing';
import { Billing } from './billing';
import { Directory } from './directory';
import { countUsage, dayMs, historyDays, planState } from './release';
import {
    Store, HttpError, capacity, now, record, timestamp, type Auth, type Kind, type Row, type Table,
} from './store';

// The hosted HealthSync API. Every route answers JSON with the same CORS headers, and every
// failure becomes a JSON { detail } body: an HttpError keeps its status and message, while any
// other error, including an AssertionError, becomes a 500 that leaks no state.

type WorkerEnv = {
    DB: D1Database;
    DIRECTORY: D1Database;
    SHARD_1: D1Database;
    SHARD_2: D1Database;
    PROVISION_LIMITER: RateLimit;
    TOKEN_LIMITER: RateLimit;
    TOKEN_HASH_SECRET?: string;
    HOSTED_PUBLIC_BASE_URL?: string;
    LATEST_APP_VERSION?: string;
    MINIMUM_APP_VERSION?: string;
    MIGRATION_STATE?: string;
    PAYWALL_STATE?: string;
    PAYWALL_LAUNCH_AT?: string;
    USAGE?: AnalyticsEngineDataset;
};

// What every authenticated route needs once the service is known to be ready.
type Service = {
    releaseLegacyRequest?: () => Promise<void>;
    request: Request;
    env: WorkerEnv;
    store: Store;
    directory: Directory;
    billing: Billing;
    secret: string;
    base: string;
};

// The route that a request reached, kept outside the handler so that failures can log it.
type RequestState = { route: string };
type RoutedAuth = Auth & { billingId: string };

const cors = {
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers':
        'authorization, x-client-info, apikey, content-type, x-app-version, x-device-id',
    'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
};

const baseUrlDefault = 'https://api.healthysync.app';
const agentEndpointPath = '/api/agent/health-data';
const agentPaths = [
    '/api/agent/health-data',
    '/api/agent/metrics',
    '/api/agent/workouts',
    '/api/agent/syncs',
];
const agentSchemaVersion = 2;
// Tokens carry 32 random bytes, which is 43 characters of unpadded base64url.
const tokenRandomBytes = 32;
const tokenRandomLength = 43;
// A SHA-256 HMAC is 32 bytes, which is 64 hexadecimal characters.
const tokenHashLength = 64;
const retryAfterUnavailableSeconds = '5';
const retryAfterLimitedSeconds = '60';
const serviceNotReadyMessage = 'Service is not ready';
const routeNotFound = Symbol('route not found');

const encoder = new TextEncoder();

export default {
    async fetch(request: Request, env: WorkerEnv): Promise<Response> {
        if (request.method === 'OPTIONS') {
            return new Response(null, { status: 204, headers: cors });
        }
        const state: RequestState = { route: 'unknown' };
        try {
            return await fetchRoute(request, env, state);
        } catch (error) {
            const status = error instanceof HttpError ? error.status : 500;
            console.error('healthsync_request_failed', { route: state.route, status });
            countUsage(env.USAGE, request, 'request', state.route, status);
            const detail = error instanceof HttpError ? error.message : 'Internal server error';
            return json({ detail }, status);
        }
    },
};

async function fetchRoute(
    request: Request,
    env: WorkerEnv,
    state: RequestState,
): Promise<Response> {
    const url = new URL(request.url);
    const { DB, SHARD_1, SHARD_2 } = env;
    const store = new Store(DB);
    const directory = new Directory(env.DIRECTORY, { DB, SHARD_1, SHARD_2 });
    if (url.pathname === '/health') {
        if (request.method === 'GET') {
            state.route = 'health';
            return health(env, store, directory);
        }
    }
    const service = await serviceReady(request, env, store, directory);
    let result;
    try {
        result = await routeResult(service, url, state);
    } finally {
        await service.releaseLegacyRequest?.();
    }
    if (result === routeNotFound) {
        return json({ detail: 'Not found' }, 404);
    }
    assert(state.route !== 'unknown', 'A found route names itself before it runs');
    const serialized = serialize(result);
    const response = respond(serialized);
    if (state.route === 'billing_status') {
        response.headers.set('Cache-Control', 'no-store');
    }
    console.info('healthsync_capacity', { route: state.route, ...store.finish(serialized.bytes) });
    countUsage(env.USAGE, request, 'request', state.route, 200);
    if (store.firstSyncToday) countUsage(env.USAGE, request, 'daily_active', state.route, 200);
    return response;
}

async function health(env: WorkerEnv, store: Store, directory: Directory): Promise<Response> {
    let database = false;
    let active = false;
    try {
        await store.health();
        const routingActive = await directory.active();
        active = env.MIGRATION_STATE === 'active' && routingActive;
        database = true;
    } catch {
        // Health reports a database failure as not ready; the error itself stays private.
    }
    const ready = database && active && healthConfigured(env);
    assert(typeof ready === 'boolean', 'Readiness is reported as a boolean');
    const body = { ok: ready, ready, database, migration_state: active ? 'active' : 'locked' };
    return json(body, ready ? 200 : 503);
}

function healthConfigured(env: WorkerEnv): boolean {
    if (!env.TOKEN_HASH_SECRET) {
        return false;
    }
    if (!env.PROVISION_LIMITER) {
        return false;
    }
    return !!env.TOKEN_LIMITER;
}

// Every route except health waits for the migration and the token secret.
async function serviceReady(request: Request, env: WorkerEnv, store: Store,
    directory: Directory): Promise<Service> {
    if (env.MIGRATION_STATE !== 'active' || !await directory.active()) {
        throw new HttpError(503, 'Migration in progress; retry later');
    }
    if (!env.TOKEN_HASH_SECRET) {
        throw new HttpError(503, serviceNotReadyMessage);
    }
    const base = (env.HOSTED_PUBLIC_BASE_URL ?? baseUrlDefault).replace(/\/$/, '');
    const billing = new Billing(env.DIRECTORY);
    return { request, env, store, directory, billing, secret: env.TOKEN_HASH_SECRET, base };
}

async function routeResult(service: Service, url: URL, state: RequestState) {
    const { request, env, store } = service;
    const path = url.pathname;
    if (request.method === 'POST') {
        if (path === '/api/billing/apple/transaction') {
            state.route = 'billing_transaction';
            return billingTransaction(service);
        }
        if (path === '/api/billing/apple/notifications') {
            state.route = 'billing_notification';
            return billingNotification(service);
        }
        if (path === '/api/hosted/workspaces') {
            state.route = 'provision';
            const address = request.headers.get('CF-Connecting-IP') || 'unknown';
            await admit(env.PROVISION_LIMITER, address);
            return create(service, await jsonBody(request));
        }
        if (path === '/api/hosted/workspaces/reset') {
            state.route = 'reset';
            const auth = await authenticate(service, 'ingest');
            return create(service, await jsonBody(request), auth);
        }
        if (path === '/api/hosted/agent-token') {
            state.route = 'rotate';
            return rotate(service);
        }
        if (path === '/api/apple-health/sync') {
            state.route = 'ingest';
            const auth = await authenticate(service, 'ingest');
            const free = env.PAYWALL_STATE === 'enforced' &&
                (await resolvePlan(service, auth)).state === 'free';
            const window = free ? timestamp(new Date(Date.now() - historyDays * dayMs)
                .toISOString()) : undefined;
            return store.ingest(auth, await jsonBody(request), request.headers.get('X-App-Version'),
                window);
        }
    }
    if (request.method === 'GET') {
        if (path === '/api/app/config') {
            state.route = 'config';
            return {
                minimum_version: env.MINIMUM_APP_VERSION ?? '1.0',
                latest_version: env.LATEST_APP_VERSION ?? env.MINIMUM_APP_VERSION ?? '1.0',
                app_store_url: 'https://apps.apple.com/app/id6776575569',
            };
        }
        if (path === '/api/hosted/plan') {
            state.route = 'plan';
            return planFor(service, await authenticate(service, 'ingest'));
        }
        if (path === '/api/hosted/billing/status') {
            state.route = 'billing_status';
            const auth = await authenticate(service, 'ingest');
            const expiry = await service.billing.expiry(auth.billingId);
            return appleBillingStatus(auth.workspaceId, expiry);
        }
        if (agentPaths.includes(path)) {
            state.route = path.split('/').at(-1)!;
            return agent(service, url, state.route);
        }
    }
    return routeNotFound;
}

async function resolvePlan(service: Service, auth: RoutedAuth) {
    const createdAt = await service.store.createdAt(auth);
    const plusExpiresAt = await service.billing.expiry(auth.billingId);
    return planState(createdAt, plusExpiresAt, service.env.PAYWALL_LAUNCH_AT);
}

async function planFor(service: Service, auth: RoutedAuth) {
    const plan = await resolvePlan(service, auth);
    const hash = await tokenHash('app-account:' + auth.workspaceId, service.secret);
    return {
        workspace_id: auth.workspaceId,
        ...plan,
        paywall_enforced: service.env.PAYWALL_STATE === 'enforced',
        app_account_token: hash.slice(0, 32).replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/,
            '$1-$2-$3-$4-$5'),
        archive: null,
    };
}

async function billingTransaction(service: Service) {
    const auth = await authenticate(service, 'ingest');
    const payload = await jsonBody(service.request);
    const e = entitlement(await verifyAppleJws(payload.signed_transaction));
    await service.store.recheck(auth);
    await service.billing.entitle(auth.billingId, e);
    return planFor(service, auth);
}

async function billingNotification(service: Service) {
    const { request, env, billing } = service;
    const address = request.headers.get('CF-Connecting-IP') ?? 'unknown';
    await admit(env.TOKEN_LIMITER, 'apple:' + address);
    const notification = await verifyAppleJws((await jsonBody(request)).signedPayload);
    if (notification.data?.signedTransactionInfo) {
        const e = entitlement(await verifyAppleJws(notification.data.signedTransactionInfo));
        await billing.renew(e);
    }
    return { ok: true };
}

async function rotate(service: Service) {
    const auth = await authenticate(service, 'ingest');
    service.store.requireWritable();
    const agent_token = randomToken('hs_agent');
    const hash = await tokenHash(agent_token, service.secret);
    await service.directory.registerToken(auth.workspaceId, hash);
    await service.store.rotate(auth, {
        id: randomToken('tok'),
        workspace_id: auth.workspaceId,
        kind: 'agent_read',
        token_hash: hash,
        created_at: now(),
    });
    return {
        workspace_id: auth.workspaceId,
        agent_endpoint: service.base + agentEndpointPath,
        agent_token,
    };
}

async function agent(service: Service, url: URL, route: string) {
    const { store } = service;
    const auth = await authenticate(service, 'agent_read');
    let result: Row;
    if (route === 'health-data') {
        result = await agentHealthData(store, auth, url);
    } else {
        let table: Table = 'sync_batches';
        if (route === 'metrics') {
            table = 'health_metrics';
        } else if (route === 'workouts') {
            table = 'health_workouts';
        } else {
            assert(route === 'syncs', 'Agent routes are health data, metrics, workouts or syncs');
        }
        result = { workspace_id: auth.workspaceId, ...await store.list(table, auth, url) };
    }
    // Reading may take several batches; the token must still be valid once all of them ran.
    await store.recheck(auth);
    return result;
}

// The query order matters: summaries, then each list, then the catalog.
async function agentHealthData(store: Store, auth: Auth, url: URL) {
    const summaries = await store.summaries(auth, url);
    const metrics = await store.list('health_metrics', auth, url);
    const workouts = await store.list('health_workouts', auth, url);
    const syncs = await store.list('sync_batches', auth, url);
    const has_more = metrics.page.has_more || workouts.page.has_more || syncs.page.has_more;
    return {
        agent_schema_version: agentSchemaVersion,
        workspace_id: auth.workspaceId,
        range: { from: url.searchParams.get('from'), to: url.searchParams.get('to') },
        page: { ...metrics.page, has_more },
        catalog: await store.catalog(auth),
        metrics: metrics.items,
        workouts: workouts.items,
        syncs: syncs.items,
        ...summaries,
    };
}

async function authenticate(service: Service, kind: Kind): Promise<RoutedAuth> {
    const authorization = service.request.headers.get('Authorization') ?? '';
    const token = authorization.startsWith('Bearer ') ? authorization.slice(7).trim() : '';
    if (!token) {
        throw new HttpError(401, 'Missing bearer token');
    }
    const hash = await tokenHash(token, service.secret);
    await admit(service.env.TOKEN_LIMITER, hash);
    const route = await service.directory.resolve(hash);
    if (route.binding === 'DB') {
        service.releaseLegacyRequest = await service.directory.admitLegacyRequest(
            route.workspace_id,
        );
    }
    service.store.use(
        service.directory.database(route.binding), route.binding, route.writable === 1,
    );
    const auth = await service.store.authenticate(hash, kind, route.workspace_id);
    assert(auth.hash === hash, 'Authentication keeps the token hash');
    return { ...auth, billingId: route.billing_id };
}

// Creates a workspace with fresh tokens. A reset replaces the authenticated workspace.
async function create(service: Service, payload: Row, oldAuth?: RoutedAuth) {
    const at = now();
    const workspace_id = randomToken('wk');
    const ingest_token = randomToken('hs_ingest');
    const agent_token = randomToken('hs_agent');
    const kinds = [['ingest', ingest_token], ['agent_read', agent_token]] as const;
    const tokens = await Promise.all(kinds.map(async ([kind, token]) => ({
        id: randomToken('tok'),
        workspace_id,
        kind,
        token_hash: await tokenHash(token, service.secret),
        created_at: at,
    })));
    assert(tokens.length === kinds.length, 'Each token kind is provisioned');
    const label = typeof payload.label === 'string' ? payload.label : null;
    if (!oldAuth) {
        const shard = await service.directory.allocate();
        service.store.use(service.directory.database(shard.binding), shard.binding, true);
    }
    service.store.requireWritable();
    await service.directory.register(workspace_id, service.store.binding,
        tokens.map(token => token.token_hash), oldAuth?.billingId);
    await service.store.provision({ id: workspace_id, created_at: at, label }, tokens, oldAuth);
    if (oldAuth) {
        // The shard transaction has already invalidated the old tokens.
        await service.directory.remove(oldAuth.workspaceId).catch(() => undefined);
    }
    return {
        workspace_id,
        backend_url: service.base,
        ingest_token,
        agent_endpoint: service.base + agentEndpointPath,
        agent_token,
    };
}

function serialize(payload: unknown) {
    const body = JSON.stringify(payload);
    const bytes = encoder.encode(body).length;
    if (bytes > capacity.responseBytes) {
        throw new HttpError(503, 'Result capacity exceeded; narrow the requested range');
    }
    return { body, bytes };
}

function respond({ body }: { body: string }, status = 200) {
    assert(Number.isInteger(status), 'A status is an integer');
    assert(status >= 200, 'A status is a success or an error');
    assert(status <= 599, 'A status is a success or an error');
    const headers: Record<string, string> = { ...cors, 'Content-Type': 'application/json' };
    if (status === 503) {
        headers['Retry-After'] = retryAfterUnavailableSeconds;
    } else if (status === 429) {
        headers['Retry-After'] = retryAfterLimitedSeconds;
    }
    return new Response(body, { status, headers });
}

function json(payload: unknown, status = 200) {
    return respond(serialize(payload), status);
}

// Reads at most capacity.requestBytes, so that a client cannot make the Worker buffer more.
async function jsonBody(request: Request): Promise<Row> {
    const parts = await jsonBodyBytes(request);
    const input = await new Blob(parts).arrayBuffer();
    assert(input.byteLength <= capacity.requestBytes, 'The body was read within capacity');
    let payload: unknown;
    try {
        const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: false });
        payload = JSON.parse(decoder.decode(input));
    } catch {
        throw new HttpError(400, 'Invalid JSON body');
    }
    if (!record(payload)) {
        throw new HttpError(400, 'Expected JSON object');
    }
    return payload;
}

async function jsonBodyBytes(request: Request): Promise<Uint8Array[]> {
    const parts: Uint8Array[] = [];
    const reader = request.body?.getReader();
    if (!reader) {
        return parts;
    }
    let bytes = 0;
    // Every chunk that is not empty adds a byte, so this many reads exceed the byte capacity.
    const readsMax = capacity.requestBytes + 1;
    try {
        for (let reads = 0; reads <= readsMax; reads++) {
            const result = await reader.read();
            if (result.done) {
                assert(bytes <= capacity.requestBytes, 'A complete body fits the capacity');
                return parts;
            }
            bytes += result.value.byteLength;
            if (bytes > capacity.requestBytes) {
                break;
            }
            parts.push(result.value);
        }
        await reader.cancel();
        throw new HttpError(413, 'Request body too large');
    } finally {
        reader.releaseLock();
    }
}

function randomToken(prefix: string) {
    assert(prefix.length > 0, 'A token has a prefix');
    const random = crypto.getRandomValues(new Uint8Array(tokenRandomBytes));
    const token = prefix + '_' + random.toBase64({ alphabet: 'base64url', omitPadding: true });
    assert(token.length === prefix.length + 1 + tokenRandomLength, 'A token has 32 random bytes');
    return token;
}

// Persisted hashes must stay byte-identical to HMAC-SHA256 hex, or migrated tokens stop working.
async function tokenHash(token: string, secret: string) {
    assert(token.length > 0, 'Only a present token is hashed');
    const key = await crypto.subtle.importKey(
        'raw',
        encoder.encode(secret),
        { name: 'HMAC', hash: 'SHA-256' },
        false,
        ['sign'],
    );
    const signature = await crypto.subtle.sign('HMAC', key, encoder.encode(token));
    const hash = new Uint8Array(signature).toHex();
    assert(hash.length === tokenHashLength, 'A token hash is a SHA-256 digest in hexadecimal');
    return hash;
}

async function admit(limiter: RateLimit | undefined, key: string) {
    assert(key.length > 0, 'A rate limit key is never empty');
    if (!limiter) {
        throw new HttpError(503, serviceNotReadyMessage);
    }
    const outcome = await limiter.limit({ key });
    if (!outcome.success) {
        throw new HttpError(429, 'Too many requests');
    }
}
