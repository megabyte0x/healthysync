import { assert } from './assert';
import { entitlement, verifyAppleJws } from './apple-billing';
import { Billing } from './billing';
import { priceSheet } from './prices';
import { Directory } from './directory';
import {
    billingEnforcementMode,
    createDodoClient,
    evaluateEntitlement,
    extractWebhookSubscriptionFields,
    grandfatheredGraceEnd,
    isPlanSlug,
    isSubscriptionWebhookType,
    mapCheckoutPaymentStatus,
    planSlugForProductId,
    productIdForPlan,
    validatedReturnUrl,
    webhookMaxBytes,
    type BillingEnv,
    type DodoSubscriptionRow,
} from './dodo';
import { countUsage, dayMs, historyDays, planState } from './release';
import {
    Store, HttpError, capacity, now, record, timestamp, type Auth, type Kind, type Row, type Table,
} from './store';

// The hosted HealthSync API. Every route answers JSON with the same CORS headers, and every
// failure becomes a JSON { detail } body: an HttpError keeps its status and message, while any
// other error, including an AssertionError, becomes a 500 that leaks no state.

type WorkerEnv = BillingEnv & {
    // The original database is retired; DB stays optional for local tooling and tests only.
    DB?: D1Database;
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
    ALLOW_APPLE_SANDBOX_BILLING?: string;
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
            console.error('healthsync_request_failed', {
                route: state.route, status, ...unexpectedError(error),
            });
            countUsage(env.USAGE, request, 'request', state.route, status);
            const detail = error instanceof HttpError ? error.message : 'Internal server error';
            const body = error instanceof HttpError && error.extra
                ? { detail, ...error.extra }
                : { detail };
            return json(body, status);
        }
    },
};

const errorMessageLogLimit = 200;

// Names an unexpected error in the log only; the client still sees a generic 500.
// D1 messages carry the SQLite error and constraint names, not bound values.
function unexpectedError(error: unknown): { error_name?: string; error_message?: string } {
    if (error instanceof HttpError) return {};
    if (!(error instanceof Error)) return { error_name: typeof error };
    return {
        error_name: error.name,
        error_message: error.message.slice(0, errorMessageLogLimit),
    };
}

async function fetchRoute(
    request: Request,
    env: WorkerEnv,
    state: RequestState,
): Promise<Response> {
    const url = new URL(request.url);
    const shards = shardDatabases(env);
    const store = new Store();
    const directory = new Directory(env.DIRECTORY, shards);
    if (url.pathname === '/health') {
        if (request.method === 'GET') {
            state.route = 'health';
            return health(env, directory, shards);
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
    console.info('healthsync_capacity', { route: state.route, ...store.finish(serialized.bytes) });
    countUsage(env.USAGE, request, 'request', state.route, 200);
    if (store.firstSyncToday) countUsage(env.USAGE, request, 'daily_active', state.route, 200);
    return response;
}

// Every bound shard database, keyed by binding name; unbound names are left out.
function shardDatabases(env: WorkerEnv): Record<string, D1Database> {
    const shards: Record<string, D1Database> = {};
    for (const name of ['DB', 'SHARD_1', 'SHARD_2'] as const) {
        const db = env[name];
        if (db) shards[name] = db;
    }
    return shards;
}

async function health(env: WorkerEnv, directory: Directory,
    shards: Record<string, D1Database>): Promise<Response> {
    let database = false;
    let active = false;
    try {
        for (const db of Object.values(shards)) await new Store(db).health();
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

async function routePost(service: Service, path: string, state: RequestState) {
    const { request, env, store } = service;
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
    if (path === '/api/hosted/billing/checkout') {
        state.route = 'billing_checkout';
        return billingCheckout(service, await jsonBody(request));
    }
    if (path === '/api/hosted/billing/license-checkout') {
        state.route = 'license_checkout';
        await admit(env.PROVISION_LIMITER, request.headers.get('CF-Connecting-IP') || 'unknown');
        return licenseCheckout(service, await jsonBody(request));
    }
    if (path === '/api/hosted/billing/redeem-license') {
        state.route = 'license_redeem';
        const auth = await authenticate(service, 'ingest');
        return redeemLicense(service, auth, await jsonBody(request));
    }
    if (path === '/api/hosted/billing/portal') {
        state.route = 'billing_portal';
        return billingPortal(service, await jsonBody(request));
    }
    if (path === '/api/webhooks/dodo') {
        state.route = 'dodo_webhook';
        return dodoWebhook(service);
    }
    if (path === '/api/apple-health/sync') {
        state.route = 'ingest';
        const auth = await authenticate(service, 'ingest');
        await requireHostedEntitlement(service, auth);
        const free = env.PAYWALL_STATE === 'enforced' &&
            (await resolvePlan(service, auth)).state === 'free';
        const window = free ? timestamp(new Date(Date.now() - historyDays * dayMs)
            .toISOString()) : undefined;
        return store.ingest(auth, await jsonBody(request), request.headers.get('X-App-Version'),
            window);
    }
    return routeNotFound;
}

async function routeResult(service: Service, url: URL, state: RequestState) {
    const { request, env } = service;
    const path = url.pathname;
    if (request.method === 'POST') {
        return routePost(service, path, state);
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
        if (path === '/api/hosted/billing/prices') {
            state.route = 'billing_prices';
            return priceSheet(env, (request as { cf?: unknown }).cf);
        }
        if (path === '/api/hosted/billing/status') {
            state.route = 'billing_status';
            return billingStatus(service);
        }
        if (path.startsWith('/api/hosted/billing/checkout-sessions/')) {
            const sessionId = decodeURIComponent(
                path.slice('/api/hosted/billing/checkout-sessions/'.length),
            ).trim();
            if (sessionId && !sessionId.includes('/')) {
                state.route = 'billing_checkout_status';
                return billingCheckoutStatus(service, sessionId);
            }
        }
        if (agentPaths.includes(path)) {
            state.route = path.split('/').at(-1)!;
            return agent(service, url, state.route);
        }
    }
    return routeNotFound;
}

function allowAppleSandbox(env: WorkerEnv): boolean {
    return env.ALLOW_APPLE_SANDBOX_BILLING === 'true';
}

async function entitlementForAuth(service: Service, auth: RoutedAuth) {
    const [createdAt, appleExpiresAt, dodoRow] = await Promise.all([
        service.store.createdAt(auth),
        service.billing.expiry(auth.billingId, allowAppleSandbox(service.env)),
        service.billing.dodoSubscription(auth.billingId),
    ]);
    return evaluateEntitlement(
        auth.workspaceId,
        createdAt,
        dodoRow,
        service.env,
        appleExpiresAt,
    );
}

async function requireHostedEntitlement(service: Service, auth: RoutedAuth) {
    if (billingEnforcementMode(service.env) !== 'enforce') {
        return;
    }
    const decision = await entitlementForAuth(service, auth);
    if (!decision.access_allowed) {
        throw new HttpError(
            402,
            'Hosted storage requires an active subscription ($5/month or $15/year).',
            {
                code: 'payment_required',
                billing_status: decision.billing_status,
                grace_ends_at: decision.grace_ends_at,
            },
        );
    }
}

async function resolvePlan(service: Service, auth: RoutedAuth) {
    const createdAt = await service.store.createdAt(auth);
    const appleExpiresAt = await service.billing.expiry(
        auth.billingId, allowAppleSandbox(service.env),
    );
    const dodoRow = await service.billing.dodoSubscription(auth.billingId);
    const dodoDecision = evaluateEntitlement(
        auth.workspaceId,
        createdAt,
        dodoRow,
        service.env,
        appleExpiresAt,
    );
    let effectiveExpiry = appleExpiresAt;
    if (dodoDecision.billing_provider === 'dodo') {
        if (dodoDecision.billing_status === 'active') {
            effectiveExpiry = dodoDecision.current_period_end ?? 'lifetime';
        } else if (dodoDecision.billing_status === 'past_due') {
            effectiveExpiry = 'lifetime';
        } else if (dodoDecision.billing_status === 'cancelled' &&
            dodoDecision.cancel_at_period_end) {
            effectiveExpiry = dodoDecision.current_period_end ?? appleExpiresAt;
        }
    }
    return planState(createdAt, effectiveExpiry, service.env.PAYWALL_LAUNCH_AT);
}

async function planFor(service: Service, auth: RoutedAuth) {
    const plan = await resolvePlan(service, auth);
    const decision = await entitlementForAuth(service, auth);
    const hash = await tokenHash('app-account:' + auth.workspaceId, service.secret);
    return {
        workspace_id: auth.workspaceId,
        ...plan,
        paywall_enforced: service.env.PAYWALL_STATE === 'enforced' ||
            decision.enforcement_mode === 'enforce',
        billing_status: decision.billing_status,
        billing_provider: decision.billing_provider,
        access_allowed: decision.access_allowed,
        grace_ends_at: decision.grace_ends_at,
        plans: decision.plans,
        app_account_token: hash.slice(0, 32).replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/,
            '$1-$2-$3-$4-$5'),
        archive: null,
    };
}

async function billingTransaction(service: Service) {
    const auth = await authenticate(service, 'ingest');
    const payload = await jsonBody(service.request);
    const e = entitlement(
        await verifyAppleJws(payload.signed_transaction),
        allowAppleSandbox(service.env),
    );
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
        const e = entitlement(
            await verifyAppleJws(notification.data.signedTransactionInfo),
            allowAppleSandbox(env),
        );
        await billing.renew(e);
    }
    return { ok: true };
}

async function rotate(service: Service) {
    const auth = await authenticate(service, 'ingest');
    await requireHostedEntitlement(service, auth);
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
    await requireHostedEntitlement(service, auth);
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
    if (route.binding === 'DB' || route.draining === 1) {
        service.releaseLegacyRequest = await service.directory.admitLegacyRequest(
            route.workspace_id, route.binding,
        );
    }
    service.store.use(
        service.directory.database(route.binding), route.binding, route.writable === 1,
        route.schema,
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
        service.store.use(service.directory.database(shard.binding), shard.binding, true,
            shard.schema);
    }
    service.store.requireWritable();
    if (oldAuth) {
        const existingDodo = await service.billing.dodoSubscription(oldAuth.billingId);
        if (!existingDodo) {
            const oldCreatedAt = await service.store.createdAt(oldAuth);
            const graceEnd = grandfatheredGraceEnd(oldCreatedAt, service.env);
            if (graceEnd) {
                await service.billing.initGraceDodo(oldAuth.billingId, graceEnd, at);
            }
        }
    }
    await service.directory.register(workspace_id, service.store.binding,
        tokens.map(token => token.token_hash), oldAuth?.billingId);
    if (!oldAuth && billingEnforcementMode(service.env) === 'enforce') {
        await service.billing.initUnpaidDodo(workspace_id, at);
    }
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

async function billingStatus(service: Service) {
    const auth = await authenticate(service, 'ingest');
    return entitlementForAuth(service, auth);
}

async function assertNoDuplicateCheckout(
    service: Service,
    auth: RoutedAuth,
    dodoRow: DodoSubscriptionRow | null,
    client: ReturnType<typeof createDodoClient>,
) {
    if (dodoRow?.billing_status === 'active' || dodoRow?.billing_status === 'past_due') {
        throw new HttpError(
            409,
            'Workspace already has an active subscription; use the billing portal to manage it',
        );
    }
    const latest = await service.billing.latestCheckoutSession(auth.billingId);
    if (!latest || latest.status === 'failed' || latest.status === 'expired') {
        return;
    }
    if (latest.status === 'succeeded') {
        throw new HttpError(409, 'Payment is already confirming; refresh billing status');
    }
    try {
        const retrieved = await client.checkoutSessions.retrieve(latest.session_id as string);
        const mapped = mapCheckoutPaymentStatus(retrieved.payment_status);
        if (mapped !== latest.status) {
            await service.billing.updateCheckoutSessionStatus(
                auth.billingId,
                latest.session_id as string,
                mapped,
                now(),
            );
        }
        if (mapped === 'succeeded' || retrieved.payment_status === 'processing') {
            throw new HttpError(409, 'Payment is already confirming; refresh billing status');
        }
    } catch (error) {
        if (error instanceof HttpError) {
            throw error;
        }
    }
}

async function billingCheckout(service: Service, payload: Row) {
    const auth = await authenticate(service, 'ingest');
    if (!isPlanSlug(payload.plan)) {
        throw new HttpError(400, 'Unknown hosted billing plan');
    }
    const plan = payload.plan;
    const productId = productIdForPlan(service.env, plan);
    const returnUrl = validatedReturnUrl(service.env, payload.return_url);
    const dodoRow = await service.billing.dodoSubscription(auth.billingId);
    const client = createDodoClient(service.env, { requireApiKey: true });
    await assertNoDuplicateCheckout(service, auth, dodoRow, client);
    const existingCustomerId = dodoRow?.dodo_customer_id;
    const email = typeof payload.email === 'string' && payload.email.trim()
        ? payload.email.trim()
        : null;
    const customer = existingCustomerId
        ? { customer_id: existingCustomerId }
        : (email ? { email } : undefined);

    let session;
    try {
        session = await client.checkoutSessions.create({
            product_cart: [{ product_id: productId, quantity: 1 }],
            ...(customer ? { customer } : {}),
            metadata: {
                billing_id: auth.billingId,
                workspace_id: auth.workspaceId,
                plan_slug: plan,
            },
            return_url: returnUrl,
        });
    } catch {
        throw new HttpError(502, 'Could not start checkout session');
    }
    if (!session.session_id || !session.checkout_url) {
        throw new HttpError(502, 'Checkout provider returned an incomplete session');
    }
    const at = now();
    await service.billing.saveCheckoutSession({
        session_id: session.session_id,
        billing_id: auth.billingId,
        plan_slug: plan,
        product_id: productId,
        status: 'created',
        created_at: at,
        updated_at: at,
    });
    return {
        session_id: session.session_id,
        checkout_url: session.checkout_url,
        plan,
    };
}

async function licenseCheckout(service: Service, payload: Row) {
    if (service.env.DODO_LICENSE_CHECKOUT_ENABLED !== 'true') {
        throw new HttpError(503, 'Web checkout is not available yet');
    }
    if (!isPlanSlug(payload.plan)) {
        throw new HttpError(400, 'Unknown hosted billing plan');
    }
    const productId = productIdForPlan(service.env, payload.plan);
    if (typeof payload.return_url !== 'string' ||
        !payload.return_url.endsWith('/billing/success')) {
        throw new HttpError(400, 'Unsupported return_url');
    }
    const returnUrl = validatedReturnUrl(service.env, payload.return_url);
    const client = createDodoClient(service.env, { requireApiKey: true });
    let session;
    try {
        session = await client.checkoutSessions.create({
            product_cart: [{ product_id: productId, quantity: 1 }],
            return_url: returnUrl,
        });
    } catch {
        throw new HttpError(502, 'Could not start checkout session');
    }
    if (!session.checkout_url) {
        throw new HttpError(502, 'Checkout provider returned an incomplete session');
    }
    return { checkout_url: session.checkout_url };
}

type DodoClient = ReturnType<typeof createDodoClient>;
type LicenseClaim = NonNullable<Awaited<ReturnType<Billing['licenseClaim']>>>;

const licenseConflict = () => new HttpError(
    409, 'This license is already redeemed or the workspace has a subscription',
);
const licenseInvalid = () => new HttpError(422, 'This is not an active HealthSync Plus license');

async function redeemLicense(service: Service, auth: RoutedAuth, payload: Row) {
    const key = typeof payload.license_key === 'string' ? payload.license_key.trim() : '';
    if (!key || key.length > 256) {
        throw new HttpError(400, 'Enter the license key from your purchase email');
    }
    const keyHash = await tokenHash('dodo-license:' + key, service.secret);
    const existing = await service.billing.licenseClaim(keyHash);
    if (existing && existing.billing_id !== auth.billingId) {
        throw licenseConflict();
    }
    const client = createDodoClient(service.env, { requireApiKey: true });
    let newInstanceId: string | undefined;
    try {
        const validation = await client.licenses.validate({
            license_key: key,
            ...(existing ? { license_key_instance_id: existing.instance_id } : {}),
        });
        if (!validation.valid) {
            throw licenseInvalid();
        }
        if (existing) {
            await requireClaimStillActive(service, auth, existing);
            return entitlementForAuth(service, auth);
        }
        const instance = await client.licenses.activate(
            { license_key: key, name: auth.billingId }, { maxRetries: 0 },
        );
        newInstanceId = instance.id;
        if (!newInstanceId || !instance.license_key_id) {
            throw licenseInvalid();
        }
        await claimActivatedLicense(service, auth, client, keyHash, newInstanceId,
            instance.license_key_id);
        newInstanceId = undefined;
    } catch (error) {
        if (newInstanceId) {
            await client.licenses.deactivate({
                license_key: key, license_key_instance_id: newInstanceId,
            }).catch(() => {});
        }
        throw licenseRedeemError(error);
    }
    return entitlementForAuth(service, auth);
}

// A key already claimed by this workspace stays valid only while its subscription is.
async function requireClaimStillActive(service: Service, auth: RoutedAuth,
    existing: LicenseClaim) {
    const row = await service.billing.dodoSubscription(auth.billingId);
    if (row?.dodo_subscription_id !== existing.subscription_id ||
        (row.billing_status === 'active' && row.current_period_end &&
            row.current_period_end <= now()) ||
        (row.billing_status !== 'active' && row.billing_status !== 'past_due')) {
        throw licenseInvalid();
    }
}

async function claimActivatedLicense(service: Service, auth: RoutedAuth, client: DodoClient,
    keyHash: string, instanceId: string, licenseKeyId: string) {
    const license = await client.licenseKeys.retrieve(licenseKeyId);
    const plan = planSlugForProductId(service.env, license.product_id);
    if (!plan || license.source !== 'auto' || license.status !== 'active' ||
        !license.subscription_id || !license.customer_id) {
        throw licenseInvalid();
    }
    const subscription = await client.subscriptions.retrieve(license.subscription_id);
    const fields = extractWebhookSubscriptionFields(
        '', subscription as unknown as Row, service.env,
    );
    const at = now();
    if (fields.subscriptionId !== license.subscription_id ||
        fields.productId !== license.product_id || fields.customerId !== license.customer_id ||
        (fields.billingStatus !== 'active' && fields.billingStatus !== 'past_due') ||
        !fields.currentPeriodEnd ||
        (fields.billingStatus === 'active' && fields.currentPeriodEnd <= at)) {
        throw licenseInvalid();
    }
    const owner = await service.billing.resolveWebhookBillingId(
        fields.metadataBillingId, fields.subscriptionId,
    );
    if (owner && owner !== auth.billingId) {
        throw licenseConflict();
    }
    const claimed = await service.billing.claimLicense(keyHash, instanceId, {
        billing_id: auth.billingId,
        billing_status: fields.billingStatus,
        plan_slug: plan,
        dodo_customer_id: fields.customerId,
        dodo_subscription_id: fields.subscriptionId,
        dodo_product_id: fields.productId,
        grace_ends_at: null,
        current_period_end: fields.currentPeriodEnd,
        cancel_at_period_end: fields.cancelAtPeriodEnd,
        updated_at: at,
    });
    if (!claimed) {
        throw licenseConflict();
    }
}

function licenseRedeemError(error: unknown): HttpError {
    if (error instanceof HttpError) {
        return error;
    }
    const status = record(error) ? error.status : null;
    if (status === 400 || status === 404 || status === 422) {
        return licenseInvalid();
    }
    return new HttpError(502, 'Could not verify the license with Dodo Payments. Try again.');
}

async function billingCheckoutStatus(service: Service, sessionId: string) {
    const auth = await authenticate(service, 'ingest');
    const owned = await service.billing.checkoutSession(auth.billingId, sessionId);
    if (!owned) {
        throw new HttpError(404, 'Checkout session not found');
    }
    const client = createDodoClient(service.env, { requireApiKey: true });
    let retrieved;
    try {
        retrieved = await client.checkoutSessions.retrieve(sessionId);
    } catch {
        throw new HttpError(502, 'Could not verify checkout session');
    }
    const mappedStatus = mapCheckoutPaymentStatus(retrieved.payment_status);
    if (mappedStatus !== owned.status) {
        await service.billing.updateCheckoutSessionStatus(
            auth.billingId,
            sessionId,
            mappedStatus,
            now(),
        );
    }
    const billing = await entitlementForAuth(service, auth);
    return {
        session_id: sessionId,
        plan_slug: owned.plan_slug,
        payment_status: retrieved.payment_status ?? null,
        session_status: mappedStatus,
        billing,
    };
}

async function billingPortal(service: Service, payload: Row) {
    const auth = await authenticate(service, 'ingest');
    const dodoRow = await service.billing.dodoSubscription(auth.billingId);
    const customerId = dodoRow?.dodo_customer_id;
    if (!customerId) {
        throw new HttpError(404, 'No billing account found for this workspace');
    }
    const returnUrl = validatedReturnUrl(service.env, payload.return_url);
    const client = createDodoClient(service.env, { requireApiKey: true });
    let portal;
    try {
        portal = await client.customers.customerPortal.create(customerId, {
            return_url: returnUrl,
        });
    } catch {
        throw new HttpError(502, 'Could not open customer billing portal');
    }
    if (!portal.link) {
        throw new HttpError(502, 'Billing portal returned no URL');
    }
    return { url: portal.link };
}

async function reconcileCanonicalSubscription(
    env: WorkerEnv,
    subscriptionId: string | null,
    data: Row,
): Promise<Row> {
    if (!subscriptionId || !(env.DODO_PAYMENTS_API_KEY ?? '').trim()) {
        return data;
    }
    try {
        const apiClient = createDodoClient(env, { requireApiKey: true });
        const latest = await apiClient.subscriptions.retrieve(subscriptionId);
        if (!record(latest)) {
            return data;
        }
        const latestMeta = record(latest.metadata) && Object.keys(latest.metadata).length > 0
            ? latest.metadata
            : data.metadata;
        return { ...data, ...latest, metadata: latestMeta };
    } catch {
        return data;
    }
}

async function verifyDodoWebhook(
    service: Service,
): Promise<{ webhookId: string; type: string; data: Row }> {
    const client = createDodoClient(service.env, { requireWebhookKey: true });
    const rawBody = await rawBodyText(service.request, webhookMaxBytes);
    const webhookId = (service.request.headers.get('webhook-id') ?? '').trim();
    const webhookSignature = (service.request.headers.get('webhook-signature') ?? '').trim();
    const webhookTimestamp = (service.request.headers.get('webhook-timestamp') ?? '').trim();
    if (!webhookId || !webhookSignature || !webhookTimestamp) {
        throw new HttpError(401, 'Missing webhook signature headers');
    }
    try {
        const event = client.webhooks.unwrap(rawBody, {
            headers: {
                'webhook-id': webhookId,
                'webhook-signature': webhookSignature,
                'webhook-timestamp': webhookTimestamp,
            },
        }) as unknown as { type: string; data: Row };
        return { webhookId, type: event.type, data: record(event.data) ? event.data : {} };
    } catch {
        throw new HttpError(401, 'Invalid webhook signature');
    }
}

async function dodoWebhook(service: Service) {
    const { webhookId, type, data } = await verifyDodoWebhook(service);
    if (await service.billing.hasDodoWebhook(webhookId)) {
        return { received: true, duplicate: true };
    }
    const receivedAt = now();
    if (!isSubscriptionWebhookType(type)) {
        let refundedSubscriptionIds: string[] = [];
        if (type === 'refund.succeeded' && data.is_partial === false &&
            typeof data.payment_id === 'string' && data.payment_id) {
            const client = createDodoClient(service.env, { requireApiKey: true });
            try {
                const payment = await client.payments.retrieve(data.payment_id);
                refundedSubscriptionIds = payment.subscription_ids ??
                    (payment.subscription_id ? [payment.subscription_id] : []);
            } catch {
                throw new HttpError(503, 'Could not verify refunded payment');
            }
        }
        const res = await service.billing.applyDodoWebhookEvent({
            webhookId,
            eventType: type,
            subscriptionId: null,
            billingId: null,
            dodoRow: null,
            receivedAt,
            refundedSubscriptionIds,
        });
        return { received: true, duplicate: res.duplicate };
    }

    const initial = extractWebhookSubscriptionFields(type, data, service.env);
    const canonical = await reconcileCanonicalSubscription(
        service.env,
        initial.subscriptionId,
        data,
    );
    const fields = extractWebhookSubscriptionFields(type, canonical, service.env);
    const billingId = await service.billing.resolveWebhookBillingId(
        fields.metadataBillingId,
        fields.subscriptionId,
    );
    const dodoRow: DodoSubscriptionRow | null = billingId
        ? {
            billing_id: billingId,
            billing_status: fields.billingStatus,
            plan_slug: fields.planSlug,
            dodo_customer_id: fields.customerId,
            dodo_subscription_id: fields.subscriptionId,
            dodo_product_id: fields.productId,
            grace_ends_at: null,
            current_period_end: fields.currentPeriodEnd,
            cancel_at_period_end: fields.cancelAtPeriodEnd,
            updated_at: receivedAt,
        }
        : null;
    const res = await service.billing.applyDodoWebhookEvent({
        webhookId,
        eventType: type,
        subscriptionId: fields.subscriptionId,
        billingId,
        dodoRow,
        receivedAt,
    });
    return { received: true, duplicate: res.duplicate };
}

async function rawBodyText(request: Request, maxBytes: number): Promise<string> {
    const parts = await bodyBytes(request, maxBytes);
    const input = await new Blob(parts).arrayBuffer();
    assert(input.byteLength <= maxBytes, 'The body was read within capacity');
    try {
        const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: false });
        return decoder.decode(input);
    } catch {
        throw new HttpError(400, 'Invalid UTF-8 body');
    }
}

// Reads at most capacity.requestBytes, so that a client cannot make the Worker buffer more.
async function jsonBody(request: Request): Promise<Row> {
    const parts = await bodyBytes(request, capacity.requestBytes);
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

async function bodyBytes(request: Request, maxBytes: number): Promise<Uint8Array[]> {
    const parts: Uint8Array[] = [];
    const reader = request.body?.getReader();
    if (!reader) {
        return parts;
    }
    let bytes = 0;
    // Every chunk that is not empty adds a byte, so this many reads exceed the byte capacity.
    const readsMax = maxBytes + 1;
    try {
        for (let reads = 0; reads <= readsMax; reads++) {
            const result = await reader.read();
            if (result.done) {
                assert(bytes <= maxBytes, 'A complete body fits the capacity');
                return parts;
            }
            bytes += result.value.byteLength;
            if (bytes > maxBytes) {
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
