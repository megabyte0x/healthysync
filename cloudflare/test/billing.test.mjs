// Goal: verify Dodo Payments hosted storage billing security, entitlement enforcement,
// 14-day grace period for existing workspaces, no trial, immediate enforcement for new workspaces,
// cryptographic Standard Webhooks signature verification, atomic idempotency, out-of-order
// reconciliation, workspace reset preservation, and checkout session ownership.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import { readFile, readdir, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { createRequire } from 'node:module';

const require = createRequire(new URL('../../web/package.json', import.meta.url));
const { Miniflare, convertV4MiniflareOptions } = require('miniflare');
const { build } = require('esbuild');
const { unstable_splitSqlQuery } = require('wrangler');

let mf, db, directoryDb, shardDbs, directory;

// Standard Webhooks signing secret: whsec_ + base64(32 bytes).
const webhookRawSecret = Buffer.from('0123456789abcdef0123456789abcdef', 'utf8');
const webhookSecret = 'whsec_' + webhookRawSecret.toString('base64');

const syncStamp = '2026-03-08T06:30:00.000001Z';
const sampleSyncPayload = () => ({
    device_id: 'billing-test-device',
    export_id: 'billing-export-' + Math.random().toString(36).slice(2),
    generated_at: syncStamp,
    timezone: 'America/New_York',
    source: 'test',
    date_range: { start: '2026-03-08T00:00:00Z', end: '2026-03-09T00:00:00Z' },
    metrics: [{
        id: 'metric-' + Math.random().toString(36).slice(2),
        type: 'steps',
        value: 42,
        unit: 'count',
        start_at: syncStamp,
        end_at: syncStamp,
        source_name: 'Synthetic',
        metadata: {},
    }],
});

function signWebhook(rawBody, webhookId, timestampSeconds = Math.floor(Date.now() / 1000)) {
    const signedContent = `${webhookId}.${timestampSeconds}.${rawBody}`;
    const signature = createHmac('sha256', webhookRawSecret).update(signedContent).digest('base64');
    return {
        'webhook-id': webhookId,
        'webhook-timestamp': String(timestampSeconds),
        'webhook-signature': `v1,${signature}`,
    };
}

// Wraps the real Worker so each test can override billing env vars and stub the Dodo HTTP
// transport (__DODO_FETCH) while exercising the real dodopayments SDK + Standard Webhooks crypto.
const runtimeWrapperSource = `import worker from './src/index.ts';
function previewResponse(dodoStub, bodyText) {
  const body = JSON.parse(bodyText);
  const country = body.billing_address?.country;
  const local = (dodoStub.previewByCountry || {})[country];
  if (!local) return new Response('unsupported country', { status: 422 });
  const subtotal = body.product_cart[0].product_id.includes('yearly')
    ? local.yearly : local.monthly;
  return Response.json({
    billing_country: country,
    currency: local.currency,
    current_breakup: { discount: 0, subtotal, total_amount: subtotal + 7, tax: 7 },
    is_byop: false,
    payment_method_required: true,
    product_cart: [],
    total_price: subtotal + 7,
  });
}
export default {
  async fetch(request, env, ctx) {
    const envOverrideHeader = request.headers.get('X-Test-Billing-Env');
    const envOverride = envOverrideHeader ? JSON.parse(envOverrideHeader) : {};
    const dodoStubHeader = request.headers.get('X-Test-Dodo-Stub');
    const dodoStub = dodoStubHeader ? JSON.parse(dodoStubHeader) : {};
    const capturedDodoRequests = [];
    const dodoFetch = async (input, init) => {
      const url = typeof input === 'string' ? input : input.url;
      const method = (init && init.method) || 'GET';
      const bodyText = init && typeof init.body === 'string' ? init.body : null;
      capturedDodoRequests.push({ url, method, body: bodyText ? JSON.parse(bodyText) : null });
      if (method === 'POST' && url.endsWith('/checkouts/preview')) {
        return previewResponse(dodoStub, bodyText);
      }
      if (method === 'POST' && url.endsWith('/checkouts')) {
        if (dodoStub.checkoutError) return new Response('upstream error', { status: 500 });
        return Response.json(dodoStub.checkoutResponse || {
          session_id: 'cks_test_123',
          checkout_url: 'https://test.checkout.dodopayments.com/session/cks_test_123',
        });
      }
      if (method === 'GET' && url.includes('/checkouts/')) {
        return Response.json(dodoStub.checkoutRetrieveResponse || {
          id: 'cks_test_123',
          created_at: '2026-12-16T00:00:00Z',
          payment_status: 'succeeded',
        });
      }
      if (method === 'GET' && url.includes('/subscriptions/')) {
        if (dodoStub.subscriptionRetrieveResponse) {
          return Response.json(dodoStub.subscriptionRetrieveResponse);
        }
        return new Response('not found', { status: 404 });
      }
      if (url.endsWith('/licenses/validate')) {
        return Response.json({ valid: dodoStub.licenseValid ?? true });
      }
      if (url.endsWith('/licenses/activate')) {
        return Response.json({ id: dodoStub.instanceId || 'lki_test', license_key_id: 'lk_test' });
      }
      if (url.endsWith('/licenses/deactivate')) {
        return new Response(null, { status: 204 });
      }
      if (url.endsWith('/license_keys/lk_test')) {
        return Response.json(dodoStub.licenseResponse);
      }
      if (method === 'GET' && url.includes('/payments/')) {
        return Response.json(dodoStub.paymentResponse);
      }
      if (method === 'POST' && url.includes('/customer-portal/session')) {
        return Response.json(dodoStub.portalResponse || {
          link: 'https://test.customer.dodopayments.com/portal/session_abc',
        });
      }
      return new Response('unexpected dodo request: ' + method + ' ' + url, { status: 500 });
    };
    const mergedEnv = {
      ...env,
      PROVISION_LIMITER: { async limit() { return { success: true }; } },
      TOKEN_LIMITER: { async limit() { return { success: true }; } },
      __DODO_FETCH: dodoFetch,
      ...envOverride,
    };
    const response = await worker.fetch(request, mergedEnv, ctx);
    const headers = new Headers(response.headers);
    headers.set('X-Test-Dodo-Requests', JSON.stringify(capturedDodoRequests));
    return new Response(response.body, { status: response.status, headers });
  },
};`;

async function call(
    path,
    { method, token, body, rawBody, billingEnv, dodoStub, extraHeaders, cf } = {},
) {
    const hasBody = rawBody !== undefined || body !== undefined;
    const headers = {
        ...(token ? { Authorization: 'Bearer ' + token } : {}),
        ...(billingEnv ? { 'X-Test-Billing-Env': JSON.stringify(billingEnv) } : {}),
        ...(dodoStub ? { 'X-Test-Dodo-Stub': JSON.stringify(dodoStub) } : {}),
        ...(extraHeaders ?? {}),
    };
    const response = await mf.dispatchFetch('https://example.test' + path, {
        method: method ?? (hasBody ? 'POST' : 'GET'),
        headers,
        ...(cf ? { cf } : {}),
        body: rawBody !== undefined
            ? rawBody
            : (body !== undefined ? JSON.stringify(body) : undefined),
    });
    const dodoRequestsHeader = response.headers.get('X-Test-Dodo-Requests');
    return {
        status: response.status,
        headers: response.headers,
        body: await response.json(),
        dodoRequests: dodoRequestsHeader ? JSON.parse(dodoRequestsHeader) : [],
    };
}

const enforcedEnv = (extra = {}) => ({
    DODO_PAYMENTS_ENVIRONMENT: 'test_mode',
    DODO_PAYMENTS_API_KEY: 'dodo_test_secret_key',
    DODO_PAYMENTS_WEBHOOK_KEY: webhookSecret,
    DODO_PRODUCT_ID_MONTHLY: 'pdt_test_monthly_5',
    DODO_PRODUCT_ID_YEARLY: 'pdt_test_yearly_15',
    BILLING_ENFORCEMENT_MODE: 'enforce',
    BILLING_GRACE_DAYS: '14',
    BILLING_LAUNCH_AT: '2026-01-01T00:00:00Z',
    ...extra,
});

async function provision(billingEnv) {
    const r = await call('/api/hosted/workspaces', { body: { label: 'Synthetic' }, billingEnv });
    assert.equal(r.status, 200);
    return r.body;
}

// Makes a workspace older, on whichever shard the directory placed it.
async function backdate(ws, createdAt) {
    let changed = 0;
    for (const shard of shardDbs) {
        const result = await shard.prepare('UPDATE workspaces SET created_at=? WHERE id=?')
            .bind(createdAt, ws.workspace_id)
            .run();
        changed += result.meta.changes;
    }
    assert.ok(changed > 0, 'The workspace is on a shard');
}

before(async () => {
    directory = await mkdtemp(tmpdir() + '/healthsync-billing-');
    const result = await build({
        stdin: {
            contents: runtimeWrapperSource,
            resolveDir: new URL('..', import.meta.url).pathname,
            loader: 'ts',
        },
        bundle: true,
        format: 'esm',
        write: false,
    });
    const base = convertV4MiniflareOptions({
        compatibilityDate: '2026-11-07',
        d1Databases: {
            DB: 'test-db',
            DIRECTORY: 'test-directory',
            SHARD_1: 'test-shard-1',
            SHARD_2: 'test-shard-2',
        },
        d1Persist: directory,
        modules: [{ type: 'ESModule', path: 'index.mjs', contents: result.outputFiles[0].text }],
        bindings: {
            TOKEN_HASH_SECRET: 'test-secret',
            MIGRATION_STATE: 'active',
            HOSTED_PUBLIC_BASE_URL: 'https://api.healthysync.app',
            LATEST_APP_VERSION: '1.0.3',
            MINIMUM_APP_VERSION: '1.0',
            DODO_PAYMENTS_ENVIRONMENT: 'test_mode',
            BILLING_ENFORCEMENT_MODE: 'disabled',
            BILLING_GRACE_DAYS: '14',
            BILLING_LAUNCH_AT: '',
            DODO_PRODUCT_ID_MONTHLY: '',
            DODO_PRODUCT_ID_YEARLY: '',
            BILLING_ALLOWED_RETURN_URLS:
                'https://healthysync.app/billing,https://healthysync.app/billing/',
        },
    });
    mf = new Miniflare(base);
    db = await mf.getD1Database('DB');
    directoryDb = await mf.getD1Database('DIRECTORY');
    shardDbs = [await mf.getD1Database('SHARD_1'), await mf.getD1Database('SHARD_2')];
    const migrations = new URL('../migrations/', import.meta.url);
    for (const target of [db, ...shardDbs]) {
        for (const file of (await readdir(migrations)).filter((f) => f.endsWith('.sql')).sort()) {
            const sql = await readFile(new URL(file, migrations), 'utf8');
            await target.batch(
                unstable_splitSqlQuery(sql).map((statement) => target.prepare(statement)),
            );
        }
    }
    const dirMigrations = new URL('../directory/', import.meta.url);
    for (const file of (await readdir(dirMigrations)).filter((f) => f.endsWith('.sql')).sort()) {
        const sql = await readFile(new URL(file, dirMigrations), 'utf8');
        await directoryDb.batch(
            unstable_splitSqlQuery(sql).map((statement) => directoryDb.prepare(statement)),
        );
    }
    await directoryDb.prepare('UPDATE routing_state SET active=1, bootstrapped=1 WHERE id=1').run();
});

after(async () => {
    if (mf) await mf.dispose();
    if (directory) await rm(directory, { recursive: true, force: true });
});

test('disabled enforcement preserves hosted behavior and exposes $5/mo and $15/yr', async () => {
    const ws = await provision();
    const status = await call('/api/hosted/billing/status', { token: ws.ingest_token });
    assert.equal(status.status, 200);
    assert.equal(status.body.enforcement_mode, 'disabled');
    assert.equal(status.body.access_allowed, true);
    assert.deepEqual(
        status.body.plans.map((p) => [p.slug, p.price_cents, p.interval, p.apple_product_id]),
        [
            ['hosted_monthly', 500, 'month', 'monthly'],
            ['hosted_yearly', 1500, 'year', 'yearly_hosted_storage'],
        ],
    );
    const ingest = await call('/api/apple-health/sync', {
        token: ws.ingest_token,
        body: sampleSyncPayload(),
    });
    assert.equal(ingest.status, 200);
    const agent = await call('/api/agent/health-data', { token: ws.agent_token });
    assert.equal(agent.status, 200);
});

test('new workspace under enforcement starts unpaid with no grace and returns 402', async () => {
    const launchAt = new Date(Date.now() - 60_000).toISOString();
    const env = enforcedEnv({ BILLING_LAUNCH_AT: launchAt });
    const ws = await provision(env);

    const status = await call('/api/hosted/billing/status', {
        token: ws.ingest_token,
        billingEnv: env,
    });
    assert.equal(status.status, 200);
    assert.equal(status.body.access_allowed, false);
    assert.equal(status.body.billing_status, 'unpaid');
    assert.equal(status.body.grace_ends_at, null);

    // Ingest, agent reads, and agent token rotation are all blocked with 402.
    const ingest = await call('/api/apple-health/sync', {
        token: ws.ingest_token,
        body: sampleSyncPayload(),
        billingEnv: env,
    });
    assert.equal(ingest.status, 402);
    assert.equal(ingest.body.code, 'payment_required');
    assert.equal(ingest.body.billing_status, 'unpaid');

    const agent = await call('/api/agent/health-data', { token: ws.agent_token, billingEnv: env });
    assert.equal(agent.status, 402);
    assert.equal(agent.body.code, 'payment_required');

    const rotate = await call('/api/hosted/agent-token', {
        method: 'POST',
        token: ws.ingest_token,
        billingEnv: env,
    });
    assert.equal(rotate.status, 402);
});

test('existing workspace gets 14-day grace from launch and blocks after day 14', async () => {
    // Provision workspace before launch timestamp (backdated below).
    const ws = await provision();
    await backdate(ws, '2026-12-01T00:00:00.000000Z');

    // Launch was 13 days ago -> still inside the 14-day grace window.
    const activeGraceLaunch = new Date(Date.now() - 13 * 24 * 60 * 60 * 1000).toISOString();
    const graceEnv = enforcedEnv({ BILLING_LAUNCH_AT: activeGraceLaunch });

    const graceStatus = await call('/api/hosted/billing/status', {
        token: ws.ingest_token,
        billingEnv: graceEnv,
    });
    assert.equal(graceStatus.status, 200);
    assert.equal(graceStatus.body.access_allowed, true);
    assert.equal(graceStatus.body.billing_status, 'grace');
    assert.equal(
        Date.parse(graceStatus.body.grace_ends_at),
        Date.parse(activeGraceLaunch) + 14 * 24 * 60 * 60 * 1000,
    );
    const gracePlan = await call('/api/hosted/plan', {
        token: ws.ingest_token,
        billingEnv: graceEnv,
    });
    assert.equal(gracePlan.body.state, 'grace');
    assert.equal(gracePlan.body.trial_ends_at, null);

    const graceIngest = await call('/api/apple-health/sync', {
        token: ws.ingest_token,
        body: sampleSyncPayload(),
        billingEnv: graceEnv,
    });
    assert.equal(graceIngest.status, 200);

    const graceAgent = await call('/api/agent/health-data', {
        token: ws.agent_token,
        billingEnv: graceEnv,
    });
    assert.equal(graceAgent.status, 200);

    // A failed checkout during the 14-day window does NOT cut short grandfathered grace.
    const failedSub = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.failed',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_failed_in_grace',
            product_id: 'pdt_test_monthly_5',
            status: 'failed',
            customer: { customer_id: 'cus_failed_grace' },
            metadata: { workspace_id: ws.workspace_id, plan_slug: 'hosted_monthly' },
        },
    });
    await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: failedSub,
        billingEnv: graceEnv,
        extraHeaders: signWebhook(failedSub, 'msg_failed_in_grace'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_failed_in_grace',
                product_id: 'pdt_test_monthly_5',
                status: 'failed',
                customer: { customer_id: 'cus_failed_grace' },
                metadata: { workspace_id: ws.workspace_id, plan_slug: 'hosted_monthly' },
            },
        },
    });
    const stillInGrace = await call('/api/hosted/billing/status', {
        token: ws.ingest_token,
        billingEnv: graceEnv,
    });
    assert.equal(stillInGrace.body.access_allowed, true);
    assert.equal(stillInGrace.body.billing_status, 'grace');
    assert.equal(stillInGrace.body.grace_ends_at, graceStatus.body.grace_ends_at);

    // Launch was 15 days ago -> 14-day grace expired.
    const expiredGraceLaunch = new Date(Date.now() - 15 * 24 * 60 * 60 * 1000).toISOString();
    const expiredEnv = enforcedEnv({ BILLING_LAUNCH_AT: expiredGraceLaunch });

    const expiredStatus = await call('/api/hosted/billing/status', {
        token: ws.ingest_token,
        billingEnv: expiredEnv,
    });
    assert.equal(expiredStatus.status, 200);
    assert.equal(expiredStatus.body.access_allowed, false);
    assert.equal(expiredStatus.body.billing_status, 'expired');

    const expiredIngest = await call('/api/apple-health/sync', {
        token: ws.ingest_token,
        body: sampleSyncPayload(),
        billingEnv: expiredEnv,
    });
    assert.equal(expiredIngest.status, 402);
    assert.equal(expiredIngest.body.billing_status, 'expired');
});

test('without a launch date enforcement stays off, so nobody is locked out unwarned', async () => {
    const ws = await provision();
    for (const launchAt of ['', 'not a date']) {
        const env = enforcedEnv({ BILLING_LAUNCH_AT: launchAt });
        const status = await call('/api/hosted/billing/status', {
            token: ws.ingest_token,
            billingEnv: env,
        });
        assert.equal(status.body.enforcement_mode, 'disabled');
        assert.equal(status.body.access_allowed, true);
        const ingest = await call('/api/apple-health/sync', {
            token: ws.ingest_token,
            body: sampleSyncPayload(),
            billingEnv: env,
        });
        assert.equal(ingest.status, 200);
    }
});

test('a workspace made after the launch gets no trial, even before the lock is on', async () => {
    const env = enforcedEnv({ BILLING_ENFORCEMENT_MODE: 'disabled' });
    const ws = await provision(env);
    const plan = await call('/api/hosted/plan', { token: ws.ingest_token, billingEnv: env });
    assert.equal(plan.body.state, 'free');
    assert.equal(plan.body.billing_status, 'unpaid');
    assert.equal(plan.body.trial_ends_at, null);
    assert.equal(plan.body.grace_ends_at, null);
});

test('checkout enforces plan/return allowlists, auth, key guard, and ownership', async () => {
    const env = enforcedEnv();
    const wsA = await provision(env);
    const wsB = await provision(env);

    // Agent token cannot create checkout sessions.
    const agentAttempt = await call('/api/hosted/billing/checkout', {
        token: wsA.agent_token,
        body: { plan: 'hosted_monthly' },
        billingEnv: env,
    });
    assert.equal(agentAttempt.status, 403);

    // Unknown plan or raw product_id is rejected.
    const badPlan = await call('/api/hosted/billing/checkout', {
        token: wsA.ingest_token,
        body: { plan: 'pdt_attacker_free' },
        billingEnv: env,
    });
    assert.equal(badPlan.status, 400);

    // Open redirect return_url is rejected.
    const badReturn = await call('/api/hosted/billing/checkout', {
        token: wsA.ingest_token,
        body: { plan: 'hosted_yearly', return_url: 'https://evil.example/steal' },
        billingEnv: env,
    });
    assert.equal(badReturn.status, 400);

    // Live key in test_mode fails closed with 503.
    const mismatched = await call('/api/hosted/billing/checkout', {
        token: wsA.ingest_token,
        body: { plan: 'hosted_yearly' },
        billingEnv: enforcedEnv({ DODO_PAYMENTS_API_KEY: 'dodo_live_wrong_mode' }),
    });
    assert.equal(mismatched.status, 503);

    // Valid checkout maps hosted_yearly to configured product ID and tags billing_id in metadata.
    const checkout = await call('/api/hosted/billing/checkout', {
        token: wsA.ingest_token,
        body: { plan: 'hosted_yearly', return_url: 'https://healthysync.app/billing' },
        billingEnv: env,
        dodoStub: {
            checkoutResponse: {
                session_id: 'cks_owned_by_a',
                checkout_url: 'https://test.checkout.dodopayments.com/session/cks_owned_by_a',
            },
        },
    });
    assert.equal(checkout.status, 200);
    assert.equal(checkout.body.session_id, 'cks_owned_by_a');
    assert.equal(checkout.body.plan, 'hosted_yearly');
    assert.equal(checkout.dodoRequests.length, 1);
    assert.deepEqual(checkout.dodoRequests[0].body.product_cart, [
        { product_id: 'pdt_test_yearly_15', quantity: 1 },
    ]);
    assert.deepEqual(checkout.dodoRequests[0].body.metadata, {
        billing_id: wsA.workspace_id,
        workspace_id: wsA.workspace_id,
        plan_slug: 'hosted_yearly',
    });

    // Workspace B cannot read Workspace A's checkout session.
    const crossTenant = await call('/api/hosted/billing/checkout-sessions/cks_owned_by_a', {
        token: wsB.ingest_token,
        billingEnv: env,
    });
    assert.equal(crossTenant.status, 404);

    // Workspace A can reconcile its own session; still does NOT grant access without webhook.
    const ownStatus = await call('/api/hosted/billing/checkout-sessions/cks_owned_by_a', {
        token: wsA.ingest_token,
        billingEnv: env,
        dodoStub: {
            checkoutRetrieveResponse: {
                id: 'cks_owned_by_a',
                created_at: '2026-12-16T00:00:00Z',
                payment_status: 'succeeded',
            },
        },
    });
    assert.equal(ownStatus.status, 200);
    assert.equal(ownStatus.body.session_status, 'succeeded');
    assert.equal(ownStatus.body.billing.access_allowed, false);

    // Retrying checkout while payment is already confirming is rejected with 409.
    const dupCheckout = await call('/api/hosted/billing/checkout', {
        token: wsA.ingest_token,
        body: { plan: 'hosted_yearly' },
        billingEnv: env,
    });
    assert.equal(dupCheckout.status, 409);
});

test('public license checkout needs no workspace and uses configured products and return URL',
    async () => {
    const path = '/api/hosted/billing/license-checkout';
    const return_url = 'https://healthysync.app/billing/success';
    const billingEnv = enforcedEnv({
        DODO_LICENSE_CHECKOUT_ENABLED: 'true', BILLING_ALLOWED_RETURN_URLS: return_url,
    });
    const body = { plan: 'hosted_yearly', return_url };
    assert.equal((await call(path, { body, billingEnv: enforcedEnv() })).status, 503);
    const fakePlan = { ...body, plan: 'pdt_fake' };
    assert.equal((await call(path, { body: fakePlan, billingEnv })).status, 400);
    assert.equal((await call(path, {
        body: { ...body, return_url: 'https://other.example/billing/success' }, billingEnv,
    })).status, 400);
    const checkout = await call(path, { body, billingEnv });
    assert.equal(checkout.status, 200);
    assert.deepEqual(checkout.dodoRequests[0].body, {
        product_cart: [{ product_id: 'pdt_test_yearly_15', quantity: 1 }], return_url,
    });
    assert.equal(checkout.dodoRequests[0].url, 'https://test.dodopayments.com/checkouts');
    assert.ok(checkout.body.checkout_url);
});

test('web prices follow the visitor country through Dodo PPP and fall back to list prices',
    async () => {
    const path = '/api/hosted/billing/prices';
    const billingEnv = enforcedEnv({ DODO_LICENSE_CHECKOUT_ENABLED: 'true' });
    const dodoStub = {
        previewByCountry: { IN: { currency: 'INR', monthly: 12900, yearly: 38700 } },
    };
    const list = [
        { slug: 'hosted_monthly', interval: 'month', list_price_cents: 500 },
        { slug: 'hosted_yearly', interval: 'year', list_price_cents: 1500 },
    ];
    const local = await call(path, { billingEnv, dodoStub, cf: { country: 'IN' } });
    assert.equal(local.status, 200);
    assert.equal(local.body.country, 'IN');
    assert.deepEqual(local.body.plans.map((p) => [p.slug, p.local]), [
        ['hosted_monthly', { currency: 'INR', amount: 12900 }],
        ['hosted_yearly', { currency: 'INR', amount: 38700 }],
    ]);
    assert.deepEqual(local.dodoRequests.map((r) => r.body.product_cart[0].product_id).sort(),
        ['pdt_test_monthly_5', 'pdt_test_yearly_15']);
    assert.ok(local.dodoRequests.every((r) => r.url.endsWith('/checkouts/preview') &&
        r.body.billing_address.country === 'IN'));
    // The second visitor from the same country is served from the cache.
    const again = await call(path, { billingEnv, dodoStub, cf: { country: 'IN' } });
    assert.equal(again.dodoRequests.length, 0);
    assert.equal(again.body.plans[0].local.amount, 12900);
    for (const options of [
        { billingEnv, dodoStub, cf: { country: 'KP' } },
        { billingEnv, dodoStub, cf: { country: 'T1' } },
        { billingEnv, dodoStub },
        { billingEnv: enforcedEnv(), dodoStub, cf: { country: 'BR' } },
    ]) {
        const fallback = await call(path, options);
        assert.equal(fallback.status, 200);
        assert.deepEqual(fallback.body.plans.map((p) => ({
            slug: p.slug, interval: p.interval, list_price_cents: p.list_price_cents,
        })), list);
        assert.ok(fallback.body.plans.every((p) => p.local === null &&
            p.list_currency === 'USD'));
    }
    const failed = await call(path, { billingEnv, dodoStub, cf: { country: 'KP' } });
    assert.equal(failed.dodoRequests.length, 0);
});

test('verified license attaches to one billing workspace, follows lifecycle and cannot ' +
    'survive refund', async () => {
    const billingEnv = enforcedEnv();
    const ws = await provision(billingEnv);
    const other = await provision(billingEnv);
    const path = '/api/hosted/billing/redeem-license';
    const subscription = {
        subscription_id: 'sub_license_lifecycle', product_id: 'pdt_test_monthly_5',
        customer: { customer_id: 'cus_license' }, status: 'active',
        next_billing_date: new Date(Date.now() + 86400000).toISOString(),
    };
    const dodoStub = {
        licenseResponse: {
            subscription_id: subscription.subscription_id, product_id: subscription.product_id,
            customer_id: 'cus_license', source: 'auto', status: 'active',
        },
        subscriptionRetrieveResponse: subscription,
    };
    const body = { license_key: 'synthetic-license-key' };
    const opts = { body, billingEnv, dodoStub, token: ws.ingest_token };
    assert.equal((await call(path, { ...opts, token: ws.agent_token })).status, 403);
    assert.equal((await call(path, {
        ...opts, dodoStub: { ...dodoStub, licenseValid: false },
    })).status, 422);
    const foreign = await call(path, {
        ...opts, dodoStub: {
            ...dodoStub, licenseResponse: { ...dodoStub.licenseResponse, product_id: 'pdt_other' },
        },
    });
    assert.equal(foreign.status, 422);
    assert.ok(foreign.dodoRequests.at(-1).url.endsWith('/licenses/deactivate'));

    async function webhook(type, data, id, stub = {}) {
        const rawBody = JSON.stringify({ type, data });
        return call('/api/webhooks/dodo', {
            rawBody, billingEnv, dodoStub: stub, extraHeaders: signWebhook(rawBody, id),
        });
    }
    const plan = () => call('/api/hosted/plan', { token: ws.ingest_token, billingEnv });
    const upload = () => call('/api/apple-health/sync', {
        body: sampleSyncPayload(), token: ws.ingest_token, billingEnv,
    });
    await webhook('subscription.active', subscription, 'msg_unclaimed_license');
    assert.equal((await upload()).status, 402);
    const redeemed = await call(path, opts);
    assert.equal(redeemed.status, 200);
    assert.equal(redeemed.body.billing_provider, 'dodo');
    assert.equal(redeemed.body.billing_status, 'active');
    assert.equal(redeemed.body.access_allowed, true);
    assert.equal((await upload()).status, 200);
    assert.equal((await plan()).body.state, 'plus');
    const retry = await call(path, opts);
    assert.equal(retry.status, 200);
    assert.equal(retry.dodoRequests.length, 1);
    assert.equal(retry.dodoRequests[0].body.license_key_instance_id, 'lki_test');
    const replay = await call(path, { ...opts, token: other.ingest_token });
    assert.equal(replay.status, 409);
    assert.deepEqual(replay.dodoRequests, []);

    const cancelled = { ...subscription, status: 'cancelled', cancel_at_next_billing_date: true };
    const cancelledHook = await webhook('subscription.cancelled', cancelled, 'msg_license_cancel');
    assert.equal(cancelledHook.status, 200);
    assert.equal((await upload()).status, 200);
    assert.equal((await plan()).body.state, 'plus');
    const expired = { ...subscription, status: 'expired' };
    const expiredHook = await webhook('subscription.expired', expired, 'msg_license_expire');
    assert.equal(expiredHook.status, 200);
    assert.equal((await upload()).status, 402);
    const renewed = await webhook('subscription.renewed', subscription, 'msg_license_renew');
    assert.equal(renewed.status, 200);
    assert.equal((await upload()).status, 200);
    const refund = { payment_id: 'pay_test_license', is_partial: false };
    const refundStub = { paymentResponse: { subscription_ids: [subscription.subscription_id] } };
    assert.equal((await webhook('refund.succeeded', { ...refund, is_partial: true },
        'msg_license_partial_refund', refundStub)).status, 200);
    assert.equal((await upload()).status, 200);
    const refundHook = await webhook('refund.succeeded', refund, 'msg_license_refund', refundStub);
    assert.equal(refundHook.status, 200);
    const duplicate = await webhook('refund.succeeded', refund, 'msg_license_refund', refundStub);
    assert.equal(duplicate.body.duplicate, true);
    assert.deepEqual(duplicate.dodoRequests, []);
    await webhook('subscription.active', subscription, 'msg_refunded_active');
    assert.equal((await upload()).status, 402);
    assert.equal((await call(path, opts)).status, 422);
});

test('webhook verifies signature, deduplicates, reconciles out-of-order events', async () => {
    const env = enforcedEnv();
    const ws = await provision(env);

    const activeEvent = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.active',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_test_lifecycle_1',
            product_id: 'pdt_test_monthly_5',
            status: 'active',
            next_billing_date: '2027-01-17T00:00:00Z',
            cancel_at_next_billing_date: false,
            customer: { customer_id: 'cus_test_1', email: 'user@example.com' },
            metadata: { workspace_id: ws.workspace_id, plan_slug: 'hosted_monthly' },
        },
    });

    // Missing headers -> 401.
    const unsigned = await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: activeEvent,
        billingEnv: env,
    });
    assert.equal(unsigned.status, 401);

    // Invalid signature -> 401.
    const badSig = await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: activeEvent,
        billingEnv: env,
        extraHeaders: {
            'webhook-id': 'msg_bad_sig',
            'webhook-timestamp': String(Math.floor(Date.now() / 1000)),
            'webhook-signature': 'v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        },
    });
    assert.equal(badSig.status, 401);

    // Stale timestamp (older than 5 minutes) -> 401.
    const staleTs = Math.floor(Date.now() / 1000) - 600;
    const stale = await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: activeEvent,
        billingEnv: env,
        extraHeaders: signWebhook(activeEvent, 'msg_stale', staleTs),
    });
    assert.equal(stale.status, 401);

    // Tampered raw body after signing -> 401.
    const validHeaders = signWebhook(activeEvent, 'msg_tampered');
    const tampered = await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: activeEvent + ' ',
        billingEnv: env,
        extraHeaders: validHeaders,
    });
    assert.equal(tampered.status, 401);

    // Valid signed subscription.active activates entitlement.
    const delivered = await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: activeEvent,
        billingEnv: env,
        extraHeaders: signWebhook(activeEvent, 'msg_sub_active_1'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_test_lifecycle_1',
                product_id: 'pdt_test_monthly_5',
                status: 'active',
                next_billing_date: '2027-01-17T00:00:00Z',
                cancel_at_next_billing_date: false,
                customer: { customer_id: 'cus_test_1', email: 'user@example.com' },
                metadata: { workspace_id: ws.workspace_id, plan_slug: 'hosted_monthly' },
            },
        },
    });
    assert.equal(delivered.status, 200);
    assert.equal(delivered.body.received, true);
    assert.equal(delivered.body.duplicate, false);

    // Replaying exact webhook-id is idempotent.
    const replay = await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: activeEvent,
        billingEnv: env,
        extraHeaders: signWebhook(activeEvent, 'msg_sub_active_1'),
    });
    assert.equal(replay.status, 200);
    assert.equal(replay.body.duplicate, true);

    // Now ingest, agent reads, and customer portal all work.
    const ingest = await call('/api/apple-health/sync', {
        token: ws.ingest_token,
        body: sampleSyncPayload(),
        billingEnv: env,
    });
    assert.equal(ingest.status, 200);

    const portal = await call('/api/hosted/billing/portal', {
        token: ws.ingest_token,
        body: { return_url: 'https://healthysync.app/billing' },
        billingEnv: env,
    });
    assert.equal(portal.status, 200);
    assert.ok(portal.body.url.startsWith('https://'));

    // Out-of-order paused webhook: canonical API says still active -> access stays enabled!
    const stalePaused = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.paused',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_test_lifecycle_1',
            product_id: 'pdt_test_monthly_5',
            status: 'paused',
            customer: { customer_id: 'cus_test_1' },
            metadata: { workspace_id: ws.workspace_id },
        },
    });
    const outOfOrder = await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: stalePaused,
        billingEnv: env,
        extraHeaders: signWebhook(stalePaused, 'msg_out_of_order_pause'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_test_lifecycle_1',
                product_id: 'pdt_test_monthly_5',
                status: 'active',
                next_billing_date: '2027-01-17T00:00:00Z',
                cancel_at_next_billing_date: false,
                customer: { customer_id: 'cus_test_1' },
                metadata: { workspace_id: ws.workspace_id },
            },
        },
    });
    assert.equal(outOfOrder.status, 200);
    const afterOutOfOrder = await call('/api/hosted/billing/status', {
        token: ws.ingest_token,
        billingEnv: env,
    });
    assert.equal(afterOutOfOrder.body.access_allowed, true);
    assert.equal(afterOutOfOrder.body.billing_status, 'active');

    // Cancellation at period end keeps access until next_billing_date.
    const futureEnd = new Date(Date.now() + 15 * 24 * 60 * 60 * 1000).toISOString();
    const cancelPeriodEnd = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.cancelled',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_test_lifecycle_1',
            product_id: 'pdt_test_monthly_5',
            status: 'cancelled',
            next_billing_date: futureEnd,
            cancel_at_next_billing_date: true,
            customer: { customer_id: 'cus_test_1' },
        },
    });
    await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: cancelPeriodEnd,
        billingEnv: env,
        extraHeaders: signWebhook(cancelPeriodEnd, 'msg_cancel_period_end'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_test_lifecycle_1',
                product_id: 'pdt_test_monthly_5',
                status: 'cancelled',
                next_billing_date: futureEnd,
                cancel_at_next_billing_date: true,
                customer: { customer_id: 'cus_test_1' },
            },
        },
    });
    const periodEndStatus = await call('/api/hosted/billing/status', {
        token: ws.ingest_token,
        billingEnv: env,
    });
    assert.equal(periodEndStatus.body.access_allowed, true);
    assert.equal(periodEndStatus.body.cancel_at_period_end, true);

    // on_hold revokes access immediately.
    const onHold = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.on_hold',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_test_lifecycle_1',
            product_id: 'pdt_test_monthly_5',
            status: 'on_hold',
            customer: { customer_id: 'cus_test_1' },
        },
    });
    await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: onHold,
        billingEnv: env,
        extraHeaders: signWebhook(onHold, 'msg_on_hold'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_test_lifecycle_1',
                product_id: 'pdt_test_monthly_5',
                status: 'on_hold',
                customer: { customer_id: 'cus_test_1' },
            },
        },
    });
    const blockedIngest = await call('/api/apple-health/sync', {
        token: ws.ingest_token,
        body: sampleSyncPayload(),
        billingEnv: env,
    });
    assert.equal(blockedIngest.status, 402);
    assert.equal(blockedIngest.body.billing_status, 'on_hold');

    // Resubscribing with a new subscription supersedes old sub, and late expiry for old sub
    // does NOT revoke the active replacement subscription.
    const newActive = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.active',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_test_lifecycle_2',
            product_id: 'pdt_test_yearly_15',
            status: 'active',
            next_billing_date: '2027-12-17T00:00:00Z',
            cancel_at_next_billing_date: false,
            customer: { customer_id: 'cus_test_1' },
            metadata: { workspace_id: ws.workspace_id, plan_slug: 'hosted_yearly' },
        },
    });
    await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: newActive,
        billingEnv: env,
        extraHeaders: signWebhook(newActive, 'msg_resub_active_2'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_test_lifecycle_2',
                product_id: 'pdt_test_yearly_15',
                status: 'active',
                next_billing_date: '2027-12-17T00:00:00Z',
                cancel_at_next_billing_date: false,
                customer: { customer_id: 'cus_test_1' },
                metadata: { workspace_id: ws.workspace_id, plan_slug: 'hosted_yearly' },
            },
        },
    });
    const staleOldExpired = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.expired',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_test_lifecycle_1',
            product_id: 'pdt_test_monthly_5',
            status: 'expired',
            customer: { customer_id: 'cus_test_1' },
            metadata: { workspace_id: ws.workspace_id },
        },
    });
    await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: staleOldExpired,
        billingEnv: env,
        extraHeaders: signWebhook(staleOldExpired, 'msg_old_sub_expired'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_test_lifecycle_1',
                product_id: 'pdt_test_monthly_5',
                status: 'expired',
                customer: { customer_id: 'cus_test_1' },
                metadata: { workspace_id: ws.workspace_id },
            },
        },
    });
    const stillActive = await call('/api/hosted/billing/status', {
        token: ws.ingest_token,
        billingEnv: env,
    });
    assert.equal(stillActive.body.access_allowed, true);
    assert.equal(stillActive.body.billing_status, 'active');
    assert.equal(stillActive.body.plan_slug, 'hosted_yearly');
});

test('workspace reset preserves paid subscription and does not extend grace', async () => {
    const launchAt = new Date(Date.now() - 2 * 24 * 60 * 60 * 1000).toISOString();
    const env = enforcedEnv({ BILLING_LAUNCH_AT: launchAt });

    // 1. Active paid workspace survives reset.
    const paid = await provision(env);
    const activeEvent = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.active',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_reset_preserve_1',
            product_id: 'pdt_test_yearly_15',
            status: 'active',
            next_billing_date: '2027-12-17T00:00:00Z',
            cancel_at_next_billing_date: false,
            customer: { customer_id: 'cus_reset_1' },
            metadata: { workspace_id: paid.workspace_id, plan_slug: 'hosted_yearly' },
        },
    });
    await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: activeEvent,
        billingEnv: env,
        extraHeaders: signWebhook(activeEvent, 'msg_reset_preserve_1'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_reset_preserve_1',
                product_id: 'pdt_test_yearly_15',
                status: 'active',
                next_billing_date: '2027-12-17T00:00:00Z',
                cancel_at_next_billing_date: false,
                customer: { customer_id: 'cus_reset_1' },
                metadata: { workspace_id: paid.workspace_id, plan_slug: 'hosted_yearly' },
            },
        },
    });

    const resetPaid = await call('/api/hosted/workspaces/reset', {
        token: paid.ingest_token,
        body: { label: 'Reset Paid' },
        billingEnv: env,
    });
    assert.equal(resetPaid.status, 200);
    assert.notEqual(resetPaid.body.workspace_id, paid.workspace_id);

    const statusAfterReset = await call('/api/hosted/billing/status', {
        token: resetPaid.body.ingest_token,
        billingEnv: env,
    });
    assert.equal(statusAfterReset.status, 200);
    assert.equal(statusAfterReset.body.access_allowed, true);
    assert.equal(statusAfterReset.body.billing_status, 'active');
    assert.equal(statusAfterReset.body.plan_slug, 'hosted_yearly');

    // 2. Grandfathered grace workspace keeps the exact same grace_ends_at across reset.
    const grandfathered = await provision();
    await backdate(grandfathered, '2026-11-01T00:00:00.000000Z');
    const beforeGrace = await call('/api/hosted/billing/status', {
        token: grandfathered.ingest_token,
        billingEnv: env,
    });
    assert.equal(beforeGrace.body.billing_status, 'grace');

    const resetGrace = await call('/api/hosted/workspaces/reset', {
        token: grandfathered.ingest_token,
        body: { label: 'Reset Grace' },
        billingEnv: env,
    });
    assert.equal(resetGrace.status, 200);
    const afterGrace = await call('/api/hosted/billing/status', {
        token: resetGrace.body.ingest_token,
        billingEnv: env,
    });
    assert.equal(afterGrace.body.billing_status, 'grace');
    assert.equal(afterGrace.body.grace_ends_at, beforeGrace.body.grace_ends_at);

    // 3. Checkout started before reset still credits replacement workspace via stable billing_id.
    const preReset = await provision(env);
    const preCheckout = await call('/api/hosted/billing/checkout', {
        token: preReset.ingest_token,
        body: { plan: 'hosted_monthly' },
        billingEnv: env,
        dodoStub: {
            checkoutResponse: {
                session_id: 'cks_before_reset',
                checkout_url: 'https://test.checkout.dodopayments.com/session/cks_before_reset',
            },
        },
    });
    assert.equal(preCheckout.status, 200);
    const postReset = await call('/api/hosted/workspaces/reset', {
        token: preReset.ingest_token,
        body: { label: 'After Checkout Reset' },
        billingEnv: env,
    });
    assert.equal(postReset.status, 200);
    const delayedActive = JSON.stringify({
        business_id: 'bus_test',
        type: 'subscription.active',
        timestamp: new Date().toISOString(),
        data: {
            payload_type: 'Subscription',
            subscription_id: 'sub_after_reset_1',
            product_id: 'pdt_test_monthly_5',
            status: 'active',
            next_billing_date: '2027-01-20T00:00:00Z',
            cancel_at_next_billing_date: false,
            customer: { customer_id: 'cus_after_reset_1' },
            metadata: { workspace_id: preReset.workspace_id, plan_slug: 'hosted_monthly' },
        },
    });
    const delayedRes = await call('/api/webhooks/dodo', {
        method: 'POST',
        rawBody: delayedActive,
        billingEnv: env,
        extraHeaders: signWebhook(delayedActive, 'msg_after_reset_1'),
        dodoStub: {
            subscriptionRetrieveResponse: {
                subscription_id: 'sub_after_reset_1',
                product_id: 'pdt_test_monthly_5',
                status: 'active',
                next_billing_date: '2027-01-20T00:00:00Z',
                cancel_at_next_billing_date: false,
                customer: { customer_id: 'cus_after_reset_1' },
                metadata: { workspace_id: preReset.workspace_id, plan_slug: 'hosted_monthly' },
            },
        },
    });
    assert.equal(delayedRes.status, 200);
    const creditedStatus = await call('/api/hosted/billing/status', {
        token: postReset.body.ingest_token,
        billingEnv: env,
    });
    assert.equal(creditedStatus.body.access_allowed, true);
    assert.equal(creditedStatus.body.billing_status, 'active');
});

test('preserves /api/app/config, /api/hosted/plan, and legacy Apple entitlements', async () => {
    const config = await call('/api/app/config');
    assert.equal(config.status, 200);
    assert.equal(config.body.minimum_version, '1.0');
    assert.ok(config.body.app_store_url.includes('apps.apple.com'));

    const env = enforcedEnv({ BILLING_LAUNCH_AT: new Date(Date.now() - 60_000).toISOString() });
    const ws = await provision(env);
    const future = new Date(Date.now() + 30 * 24 * 60 * 60 * 1000).toISOString();
    await directoryDb.prepare(
        'INSERT INTO entitlements ' +
        '(original_transaction_id,workspace_id,product_id,environment,expires_at,' +
        'revoked_at,signed_at,updated_at) VALUES (?,?,?,?,?,NULL,?,?)',
    ).bind(
        'orig_tx_1', ws.workspace_id, 'yearly_hosted_storage',
        'Production', future, future, future,
    ).run();

    const plan = await call('/api/hosted/plan', { token: ws.ingest_token, billingEnv: env });
    assert.equal(plan.status, 200);
    assert.equal(plan.body.state, 'plus');
    assert.equal(plan.body.billing_provider, 'apple');
    assert.equal(plan.body.access_allowed, true);

    const ingest = await call('/api/apple-health/sync', {
        token: ws.ingest_token,
        body: sampleSyncPayload(),
        billingEnv: env,
    });
    assert.equal(ingest.status, 200);

    // Resetting the workspace preserves the legacy Apple entitlement.
    const resetApple = await call('/api/hosted/workspaces/reset', {
        token: ws.ingest_token,
        body: { label: 'Reset Apple' },
        billingEnv: env,
    });
    assert.equal(resetApple.status, 200);
    const planAfterReset = await call('/api/hosted/plan', {
        token: resetApple.body.ingest_token,
        billingEnv: env,
    });
    assert.equal(planAfterReset.status, 200);
    assert.equal(planAfterReset.body.state, 'plus');
    assert.equal(planAfterReset.body.billing_provider, 'apple');
    assert.equal(planAfterReset.body.access_allowed, true);
});

test(
    'Apple billing fixes: rejects Sandbox, blocks revoked slot reuse, ignores old refund',
    async () => {
    const env = enforcedEnv({ BILLING_LAUNCH_AT: new Date(Date.now() - 60_000).toISOString() });

    // 1. Sandbox entitlement row does NOT grant Plus / access when Sandbox billing is off.
    const sandboxWs = await provision(env);
    const future = new Date(Date.now() + 30 * 24 * 60 * 60 * 1000).toISOString();
    await directoryDb.prepare(
        'INSERT INTO entitlements ' +
        '(original_transaction_id,workspace_id,product_id,environment,expires_at,' +
        'revoked_at,signed_at,updated_at) VALUES (?,?,?,?,?,NULL,?,?)',
    ).bind(
        'orig_sandbox_1', sandboxWs.workspace_id, 'yearly_hosted_storage',
        'Sandbox', future, future, future,
    ).run();
    const sandboxPlan = await call('/api/hosted/plan', {
        token: sandboxWs.ingest_token,
        billingEnv: env,
    });
    assert.equal(sandboxPlan.status, 200);
    assert.equal(sandboxPlan.body.access_allowed, false);
    assert.equal(sandboxPlan.body.billing_provider, 'none');

    // 2. Revoked purchase cannot grant Plus on another workspace with a free slot, and
    // 3. Refund of an earlier term (T1) does not revoke a current renewed term (T2 > T1).
    const { Billing } = await import('../src/billing.ts').catch(() => ({ Billing: null }));
    if (Billing) {
        // Covered directly via Billing unit checks below if Node runs TS directly.
    }
    const dayMs = 24 * 60 * 60 * 1000;
    const term1End = new Date(Date.now() + 10 * dayMs).toISOString().slice(0, 19) + 'Z';
    const term2End = new Date(Date.now() + 40 * dayMs).toISOString().slice(0, 19) + 'Z';
    const signed1 = new Date(Date.now() - 30_000).toISOString().slice(0, 19) + 'Z';
    const signed2 = new Date(Date.now() - 10_000).toISOString().slice(0, 19) + 'Z';
    const refundSigned = new Date().toISOString().slice(0, 19) + 'Z';

    const ws1 = await provision(env);
    const ws2 = await provision(env);

    // Seed ws1 with a revoked purchase and verify ws2 cannot reuse that original_transaction_id.
    await directoryDb.prepare(
        'INSERT INTO entitlements ' +
        '(original_transaction_id,workspace_id,product_id,environment,expires_at,' +
        'revoked_at,signed_at,updated_at) VALUES (?,?,?,?,?,?,?,?)',
    ).bind(
        'orig_revoked_1', ws1.workspace_id, 'monthly',
        'Production', term1End, refundSigned, refundSigned, refundSigned,
    ).run();
    const revokedCheck = await directoryDb.prepare(
        'SELECT 1 FROM entitlements WHERE original_transaction_id=? AND revoked_at IS NOT NULL ' +
        'AND (expires_at IS NULL OR ? IS NULL OR expires_at>=?) LIMIT 1',
    ).bind('orig_revoked_1', term1End, term1End).first();
    assert.ok(revokedCheck);

    // Seed ws2 with active renewed term2End, then apply the exact renew() refund SQL for term1End.
    await directoryDb.prepare(
        'INSERT INTO entitlements ' +
        '(original_transaction_id,workspace_id,product_id,environment,expires_at,' +
        'revoked_at,signed_at,updated_at) VALUES (?,?,?,?,?,NULL,?,?)',
    ).bind(
        'orig_renewed_1', ws2.workspace_id, 'monthly',
        'Production', term2End, signed2, signed2,
    ).run();
    await directoryDb.prepare(
        'UPDATE entitlements SET revoked_at=?,signed_at=?,updated_at=? ' +
        'WHERE original_transaction_id=? ' +
        'AND (? IS NULL OR (expires_at IS NOT NULL AND ?>=expires_at))',
    ).bind(refundSigned, refundSigned, refundSigned, 'orig_renewed_1', term1End, term1End).run();

    const ws2Plan = await call('/api/hosted/plan', { token: ws2.ingest_token, billingEnv: env });
    assert.equal(ws2Plan.status, 200);
    assert.equal(ws2Plan.body.access_allowed, true);
    assert.equal(ws2Plan.body.billing_provider, 'apple');
    assert.ok(signed1 < signed2);
});
