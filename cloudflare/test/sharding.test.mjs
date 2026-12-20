import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFile, readdir } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import {
    abortMove, bootstrap, moveWorkspace, setRoutingActive, unlockWorkspace,
} from '../scripts/workspace-migration.mjs';
import { moveMany } from '../scripts/batch-moves.mjs';

const require = createRequire(new URL('../../web/package.json', import.meta.url));
const { Miniflare, convertV4MiniflareOptions } = require('miniflare');
const { build } = require('esbuild');
const { unstable_splitSqlQuery } = require('wrangler');
const names = ['DB', 'DIRECTORY', 'SHARD_1', 'SHARD_2'];
const limiter = '{ limit: async () => ({ success: true }) }';
const product = 'com.megabyte0x.HealthSync.plus.lifetime';
const appleFixture = {
    originalTransactionId: 'synthetic-original',
    bundleId: 'com.megabyte0x.HealthSync',
    productId: product,
    environment: 'Production',
    signedDate: Date.parse('2026-01-01T00:00:00Z'),
};

const appleBillingSource = fileURLToPath(new URL('../src/apple-billing.ts', import.meta.url));

// Each synthetic JWS input maps to the decoded payload the test expects from Apple.
const appleFixtureModule = `
    import { verifyAppleJws as verify } from ${JSON.stringify(appleBillingSource)};
    export { entitlement } from ${JSON.stringify(appleBillingSource)};
    const purchased = ${JSON.stringify(appleFixture)};
    const notification = signedTransactionInfo => ({ data: { signedTransactionInfo } });
    const sandboxTerm = input => {
        const signedDate = Date.now();
        return {
            ...purchased, signedDate, environment: 'Sandbox',
            originalTransactionId: input === 'synthetic-sandbox-yearly'
                ? 'synthetic-yearly-sandbox' : 'synthetic-term-sub',
            productId: input === 'synthetic-sandbox-yearly'
                ? 'yearly_hosted_storage' : 'monthly',
            expiresDate: signedDate + 60 * 86400000,
            revocationDate: input === 'synthetic-sandbox-refund'
                ? signedDate : undefined,
        };
    };
    const fixtures = {
        'synthetic-purchase': () => purchased,
        'synthetic-renewal': () => ({
            ...purchased, signedDate: purchased.signedDate + 1000,
            productId: purchased.productId.replace('lifetime', 'yearly'),
            expiresDate: Date.now() + 86400000,
        }),
        'synthetic-revocation': () => ({
            ...purchased, signedDate: purchased.signedDate + 2000,
            revocationDate: purchased.signedDate + 2000,
        }),
        'synthetic-renewal-notification': () => notification('synthetic-renewal'),
        'synthetic-sandbox-purchase': () => ({ ...purchased, environment: 'Sandbox' }),
        'synthetic-sandbox-monthly': () => sandboxTerm('synthetic-sandbox-monthly'),
        'synthetic-sandbox-yearly': () => sandboxTerm('synthetic-sandbox-yearly'),
        'synthetic-sandbox-refund': () => sandboxTerm('synthetic-sandbox-refund'),
        'synthetic-sandbox-refund-notification': () =>
            notification('synthetic-sandbox-refund'),
        'synthetic-term1': () => ({
            ...purchased, originalTransactionId: 'synthetic-term-sub', productId: 'monthly',
            signedDate: purchased.signedDate + 1000, expiresDate: Date.now() + 5 * 86400000,
        }),
        'synthetic-term2': () => ({
            ...purchased, originalTransactionId: 'synthetic-term-sub',
            productId: 'yearly_hosted_storage', signedDate: purchased.signedDate + 2000,
            expiresDate: Date.now() + 35 * 86400000,
        }),
        'synthetic-term1-refund': () => ({
            ...purchased, originalTransactionId: 'synthetic-term-sub', productId: 'monthly',
            signedDate: purchased.signedDate + 9000, expiresDate: Date.now() + 5 * 86400000,
            revocationDate: purchased.signedDate + 9000,
        }),
        'synthetic-term1-refund-notification': () => notification('synthetic-term1-refund'),
        'synthetic-notification': () => notification('synthetic-revocation'),
    };
    export async function verifyAppleJws(input) {
        return Object.hasOwn(fixtures, input) ? fixtures[input]() : verify(input);
    }
`;

const billingFixtures = {
    name: 'synthetic-apple-signatures',
    setup(build) {
        build.onResolve({ filter: /^\.\/apple-billing$/ }, ({ importer }) =>
            importer.endsWith('/src/index.ts')
                ? { path: appleBillingSource, namespace: 'apple-fixtures' }
                : undefined);
        build.onLoad({ filter: /.*/, namespace: 'apple-fixtures' }, () => ({
            resolveDir: new URL('../src/', import.meta.url).pathname,
            contents: appleFixtureModule,
        }));
    },
};

async function migrations(db, path, through = Infinity) {
    const folder = new URL(path, import.meta.url);
    for (const name of (await readdir(folder)).filter(name => name.endsWith('.sql')).sort()) {
        if (Number(name.slice(0, 4)) > through) break;
        const sql = await readFile(new URL(name, folder), 'utf8');
        await db.batch(unstable_splitSqlQuery(sql).map(statement => db.prepare(statement)));
    }
}

const stamp = '2026-03-08T06:30:00.000001Z';
const metric = id => ({
    id, type: 'steps', value: 1, unit: 'count', start_at: stamp, end_at: stamp,
    source_name: 'Synthetic', metadata: { note: 'é 😀' },
});
const workout = {
    id: 'synthetic-workout', activity_type: 'running', duration_seconds: 10,
    start_at: stamp, end_at: stamp, source_name: 'Synthetic',
};
const exportBody = extra => ({
    device_id: 'synthetic-shared-device', export_id: 'synthetic-export',
    generated_at: stamp, timezone: 'UTC', source: 'synthetic',
    date_range: { start: stamp, end: stamp }, metrics: [], ...extra,
});
const metricsCount = (db, workspace) => db.prepare(
    'SELECT count(*) FROM health_metrics WHERE workspace_id=?',
).bind(workspace).first('count(*)');
const routedTo = (db, workspace) => db.prepare(
    'SELECT binding FROM workspace_routes WHERE workspace_id=?',
).bind(workspace).first('binding');

test('local D1 bootstrap, shard allocation and resumable moves preserve existing tokens and data',
    async t => {
        const bundle = await build({
            stdin: { resolveDir: new URL('..', import.meta.url).pathname, contents: `
                import worker from './src/index.ts';
                export default { async fetch(request, env) {
                    env = { ...env, PROVISION_LIMITER: ${limiter}, TOKEN_LIMITER: ${limiter} };
                    const usage = [];
                    env.USAGE = { writeDataPoint(data) { usage.push(data); } };
                    if (request.headers.get('X-Synthetic-Enforced')) {
                        env.PAYWALL_STATE = 'enforced';
                        env.PAYWALL_LAUNCH_AT = '2000-01-01';
                    }
                    if (request.headers.get('X-Synthetic-Apple-Sandbox')) {
                        env.ALLOW_APPLE_SANDBOX_BILLING = 'true';
                    }
                    for (const name of (request.headers.get('X-Synthetic-Full') || '').split(',')) {
                        if (name !== 'SHARD_1' && name !== 'SHARD_2') continue;
                        const db = env[name];
                        env[name] = { prepare(sql) {
                            const query = db.prepare(sql);
                            return { async all() {
                                const result = await query.all();
                                return { ...result, meta: { ...result.meta, size_after: 9e9 } };
                            } };
                        } };
                    }
                    const response = await worker.fetch(request, env);
                    response.headers.set('X-Synthetic-Usage', JSON.stringify(usage));
                    return response;
                } };
            ` },
            bundle: true, write: false, format: 'esm', platform: 'browser', logLevel: 'silent',
            plugins: [billingFixtures],
        });
        const mf = new Miniflare(convertV4MiniflareOptions({
            modules: true, script: bundle.outputFiles[0].text, compatibilityDate: '2026-10-26',
            d1Databases: Object.fromEntries(names.map(name => [name, 'synthetic-' + name])),
            bindings: {
                TOKEN_HASH_SECRET: 'synthetic-sharding-secret', MIGRATION_STATE: 'active',
                MINIMUM_APP_VERSION: '1.0', LATEST_APP_VERSION: '1.0.3', PAYWALL_STATE: 'off',
            },
            outboundService: () => new Response('Network disabled', { status: 502 }),
        }));
        t.after(() => mf.dispose());
        const env = Object.fromEntries(await Promise.all(names.map(async name =>
            [name, await mf.getD1Database(name)])));
        const { DB, DIRECTORY, SHARD_1, SHARD_2 } = env;
        await Promise.all([migrations(DIRECTORY, '../directory/'),
            ...[DB, SHARD_1, SHARD_2].map(db => migrations(db, '../migrations/'))]);

        async function call(
            path, token, body, full = '', appVersion = '', enforced = false, sandbox = false,
        ) {
            const response = await mf.dispatchFetch('https://synthetic.test' + path, {
                method: body === undefined ? 'GET' : 'POST',
                headers: { ...(token ? { authorization: 'Bearer ' + token } : {}),
                    'X-Synthetic-Full': full,
                    ...(enforced ? { 'X-Synthetic-Enforced': '1' } : {}),
                    ...(sandbox ? { 'X-Synthetic-Apple-Sandbox': '1' } : {}),
                    ...(appVersion ? { 'X-App-Version': appVersion } : {}) },
                body: body === undefined ? undefined : JSON.stringify(body),
            });
            return { status: response.status, body: await response.json(),
                retryAfter: response.headers.get('Retry-After'),
                usage: JSON.parse(response.headers.get('X-Synthetic-Usage')) };
        }
        const provisionPath = '/api/hosted/workspaces';
        const ingestPath = '/api/apple-health/sync';
        const metricsPath = '/api/agent/metrics';
        const planPath = '/api/hosted/plan';
        await assert.rejects(setRoutingActive(DIRECTORY, true), /Bootstrap/);
        assert.equal((await call('/health')).status, 503);

        await bootstrap(DIRECTORY, DB);
        await DIRECTORY.exec("UPDATE shards SET provision=1,writable=1 WHERE binding='DB'; " +
            "UPDATE shards SET provision=0 WHERE binding<>'DB';");
        await setRoutingActive(DIRECTORY, true);
        const { body: old } = await call(provisionPath, null, { label: 'synthetic legacy' });
        const { body: neighbor } = await call(provisionPath, null, {});
        const dead = 'healthkit:00000000-0000-0000-0000-000000000001';
        const live = Array.from({ length: 70 }, (_, i) => metric('synthetic-' + i));
        assert.equal((await call(ingestPath, neighbor.ingest_token,
            exportBody({ metrics: [metric('neighbor')] }))).status, 200);
        assert.equal((await call(ingestPath, old.ingest_token, exportBody({
            metrics: [...live, metric(dead)], workouts: [workout],
        }))).status, 200);
        assert.equal((await call(ingestPath, old.ingest_token,
            exportBody({ deletions: [{ kind: 'metric', id: dead }] }))).body.deleted, 1);
        await DB.prepare('INSERT INTO entitlements VALUES (?,?,?,?,?,?,?,?)').bind(
            'synthetic-legacy-purchase', old.workspace_id, product, 'Production',
            null, null, stamp, stamp,
        ).run();

        await setRoutingActive(DIRECTORY, false);
        await DIRECTORY.exec("DELETE FROM workspace_routes; " +
            "UPDATE routing_state SET bootstrapped=0; " +
            "UPDATE shards SET provision=0,writable=0 WHERE binding='DB'; " +
            "UPDATE shards SET provision=1 WHERE binding<>'DB';");
        await bootstrap(DIRECTORY, DB);
        await bootstrap(DIRECTORY, DB);
        assert.equal(await routedTo(DIRECTORY, old.workspace_id), 'DB');
        await setRoutingActive(DIRECTORY, true);
        assert.equal((await call(planPath, old.ingest_token)).body.state, 'plus');
        assert.equal((await call(metricsPath, old.agent_token)).body.items.length, live.length);
        assert.equal((await call(ingestPath, old.ingest_token, exportBody({}))).status, 503);
        assert.equal((await call(provisionPath, null, {}, 'SHARD_1,SHARD_2')).status, 503);
        const fresh = await call(provisionPath, null, {}, 'SHARD_1');
        assert.equal(fresh.status, 200);
        assert.equal(await routedTo(DIRECTORY, fresh.body.workspace_id), 'SHARD_2');
        const freshUpload = exportBody({
            device_id: 'synthetic-new-device', metrics: [metric('new')],
        });
        const freshResult = await call(ingestPath, fresh.body.ingest_token, freshUpload,
            '', '1.0.3');
        assert.equal(freshResult.status, 200);
        assert.deepEqual(freshResult.usage.map(point => point.blobs), [
            ['request', 'ingest', '200', '1.0.3'], ['daily_active', 'ingest', '200', '1.0.3'],
        ]);
        const freshRetry = await call(ingestPath, fresh.body.ingest_token, freshUpload);
        assert.equal(freshRetry.usage.length, 1);
        assert.equal(await metricsCount(SHARD_2, fresh.body.workspace_id), 1);
        assert.equal(await metricsCount(DB, fresh.body.workspace_id), 0);
        await assert.rejects(moveWorkspace(env, old.workspace_id, 'DB', 'SHARD_1', {
            retainSource: true,
            async drain() {
                for (const [path, token, body] of [
                    [metricsPath, old.agent_token],
                    [ingestPath, old.ingest_token, exportBody({})],
                    ['/api/hosted/agent-token', old.ingest_token, {}],
                    ['/api/billing/apple/transaction', old.ingest_token, {}],
                ]) {
                    const blocked = await call(path, token, body);
                    assert.equal(blocked.status, 503);
                    assert.equal(blocked.retryAfter, '5');
                    assert.match(blocked.body.detail, /Workspace migration/);
                }
                assert.equal((await call('/api/billing/apple/notifications', null,
                    { signedPayload: 'synthetic-notification' })).status, 200);
                assert.equal((await call(ingestPath, fresh.body.ingest_token, freshUpload)).status,
                    200);
                assert.equal((await call(metricsPath, fresh.body.agent_token)).status, 200);
                assert.equal((await call(metricsPath, neighbor.agent_token)).status, 200);
                await DB.prepare('UPDATE workspaces SET label=? WHERE id=?')
                    .bind('synthetic racing write', old.workspace_id).run();
            },
        }), /Source changed while locking: workspaces/);
        assert.equal(await routedTo(DIRECTORY, old.workspace_id), 'DB');
        assert.equal((await call(metricsPath, old.agent_token)).status, 503);
        assert.equal(await metricsCount(SHARD_1, old.workspace_id), 0);
        await unlockWorkspace(env, old.workspace_id);
        assert.equal((await call(metricsPath, old.agent_token)).status, 200);
        assert.equal(await metricsCount(DB, old.workspace_id), live.length);
        await assert.rejects(moveWorkspace(env, old.workspace_id, 'DB', 'SHARD_1'), /locked/);

        await setRoutingActive(DIRECTORY, false);
        assert.equal((await call(metricsPath, old.agent_token)).status, 503);
        const stop = async () => { throw new Error('synthetic interruption'); };
        await assert.rejects(moveWorkspace(env, old.workspace_id, 'DB', 'SHARD_1',
            { afterVerify: stop }), /synthetic interruption/);
        await assert.rejects(setRoutingActive(DIRECTORY, true), /incomplete/);
        assert.equal(await routedTo(DIRECTORY, old.workspace_id), 'DB');
        await SHARD_1.prepare(
            "UPDATE health_metrics SET value=42 WHERE workspace_id=? AND id='synthetic-1'",
        ).bind(old.workspace_id).run();
        await assert.rejects(moveWorkspace(env, old.workspace_id, 'DB', 'SHARD_1'),
            /checksum mismatch: health_metrics/);
        assert.equal(await metricsCount(DB, old.workspace_id), live.length);
        await abortMove(env, old.workspace_id, 'DB', 'SHARD_1');
        assert.equal(await metricsCount(SHARD_1, old.workspace_id), 0);

        await assert.rejects(moveWorkspace(env, old.workspace_id, 'DB', 'SHARD_1',
            { afterFlip: stop }), /synthetic interruption/);
        await assert.rejects(
            moveWorkspace(env, old.workspace_id, 'DB', 'SHARD_1', { retainSource: true }),
            /already in cleanup/,
        );
        assert.equal(await routedTo(DIRECTORY, old.workspace_id), 'SHARD_1');
        assert.equal(await metricsCount(DB, old.workspace_id), live.length);
        await assert.rejects(abortMove(env, old.workspace_id, 'DB', 'SHARD_1'), /after routing/);
        await setRoutingActive(DIRECTORY, true);
        assert.equal((await call(metricsPath, old.agent_token)).body.items.length, live.length);
        await setRoutingActive(DIRECTORY, false);
        await moveWorkspace(env, old.workspace_id, 'DB', 'SHARD_1');
        const alreadyMoved = await moveWorkspace(env, old.workspace_id, 'DB', 'SHARD_1');
        assert.equal(alreadyMoved.state, 'complete');
        assert.equal(await metricsCount(DB, old.workspace_id), 0);
        assert.equal(await metricsCount(DB, neighbor.workspace_id), 1);
        await setRoutingActive(DIRECTORY, true);
        const retry = await call(ingestPath, old.ingest_token,
            exportBody({ metrics: [metric(dead)] }));
        assert.equal(retry.status, 200);
        assert.equal(await metricsCount(SHARD_1, old.workspace_id), live.length);
        const workouts = await call('/api/agent/workouts', old.agent_token);
        assert.equal(workouts.body.items[0].id, workout.id);
        const rotated = await call('/api/hosted/agent-token', old.ingest_token, {});
        assert.equal(rotated.status, 200);
        assert.equal((await call(metricsPath, old.agent_token)).status, 403);
        assert.equal((await call(metricsPath, rotated.body.agent_token)).status, 200);

        await setRoutingActive(DIRECTORY, false);
        const result = await moveWorkspace(env, old.workspace_id, 'SHARD_1', 'SHARD_2');
        assert.equal(result.verified.find(row => row.table === 'health_metrics').rows, live.length);
        assert.equal(await metricsCount(SHARD_1, old.workspace_id), 0);
        await setRoutingActive(DIRECTORY, true);
        const movedMetrics = await call(metricsPath, rotated.body.agent_token);
        assert.equal(movedMetrics.body.items.length, live.length);
        assert.equal(await metricsCount(SHARD_2, fresh.body.workspace_id), 1);

        const sharedDevice = db => db.prepare('SELECT * FROM devices WHERE device_id=?')
            .bind('synthetic-shared-device').first();
        const staleDevice = await sharedDevice(SHARD_1);
        const upload = exportBody({ metrics: [metric('return-trip')] });
        assert.equal((await call(ingestPath, old.ingest_token, upload, '', '2.0')).status, 200);
        const updatedDevice = await sharedDevice(SHARD_2);
        assert.equal(updatedDevice.app_version, '2.0');
        assert.notDeepEqual(staleDevice, updatedDevice);
        await setRoutingActive(DIRECTORY, false);
        await moveWorkspace(env, old.workspace_id, 'SHARD_2', 'SHARD_1');
        assert.deepEqual(await sharedDevice(SHARD_1), updatedDevice);
        assert.equal(await routedTo(DIRECTORY, old.workspace_id), 'SHARD_1');
        assert.equal(await metricsCount(SHARD_1, old.workspace_id), live.length + 1);

        await setRoutingActive(DIRECTORY, true);
        const sharedUpload = exportBody({});
        const share = await call(ingestPath, fresh.body.ingest_token, sharedUpload, '', '3.0');
        assert.equal(share.status, 200);
        const otherWorkspaceDevice = await sharedDevice(SHARD_2);
        assert.equal(otherWorkspaceDevice.app_version, '3.0');
        await setRoutingActive(DIRECTORY, false);
        await assert.rejects(moveWorkspace(env, old.workspace_id, 'SHARD_1', 'SHARD_2'),
            /checksum mismatch: devices/);
        assert.deepEqual(await sharedDevice(SHARD_2), otherWorkspaceDevice);
        assert.equal(await routedTo(DIRECTORY, old.workspace_id), 'SHARD_1');
        await abortMove(env, old.workspace_id, 'SHARD_1', 'SHARD_2');
        await setRoutingActive(DIRECTORY, true);
        assert.equal((await call(planPath, old.ingest_token)).body.state, 'plus');
        const config = await call('/api/app/config');
        assert.deepEqual(config.body, {
            minimum_version: '1.0', latest_version: '1.0.3',
            app_store_url: 'https://apps.apple.com/app/id6776575569',
        });
        assert.equal((await call(planPath, old.ingest_token, undefined, '', '0.9')).status, 200);
        assert.equal((await call(planPath, old.agent_token)).status, 403);
        const transaction = '/api/billing/apple/transaction';
        const notification = '/api/billing/apple/notifications';
        const invalid = await call(transaction, fresh.body.ingest_token,
            { signed_transaction: 'invalid' }, '', 'not-a-version');
        assert.equal(invalid.status, 400);
        assert.deepEqual(invalid.usage[0].blobs,
            ['request', 'billing_transaction', '400', 'other']);
        const purchase = { signed_transaction: 'synthetic-purchase' };
        const plus = await call(transaction, fresh.body.ingest_token, purchase);
        assert.equal(plus.status, 200);
        assert.equal(plus.body.state, 'plus');
        assert.match(plus.body.app_account_token, /^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/);
        assert.equal((await call(transaction, old.ingest_token, purchase)).body.state, 'plus');
        const reset = await call('/api/hosted/workspaces/reset', fresh.body.ingest_token, {});
        assert.equal(reset.status, 200);
        assert.equal((await call(planPath, fresh.body.ingest_token)).status, 403);
        assert.equal((await call(planPath, reset.body.ingest_token)).body.state, 'plus');
        for (let i = 0; i < 4; i++) {
            const { body } = await call(provisionPath, null, {});
            const attached = await call(transaction, body.ingest_token, purchase);
            assert.equal(attached.status, i < 3 ? 200 : 403);
        }
        assert.equal((await call(transaction, reset.body.ingest_token, purchase)).status, 200);
        const renewal = { signedPayload: 'synthetic-renewal-notification' };
        assert.equal((await call(notification, null, renewal)).status, 200);
        const renewed = await call(planPath, reset.body.ingest_token);
        assert.equal(renewed.body.state, 'plus');
        assert(Date.parse(renewed.body.plus_expires_at) > Date.now());
        const extend = { signedPayload: 'synthetic-notification' };
        assert.equal((await call(notification, null, extend)).status, 200);
        const stalePurchase = await call(transaction, reset.body.ingest_token, purchase);
        assert.equal(stalePurchase.body.state, 'trial');
        assert.equal((await call(planPath, old.ingest_token)).body.state, 'plus');

        // Bug 1: Sandbox purchase is rejected when sandbox billing is off.
        const sandboxAttempt = await call(transaction, reset.body.ingest_token,
            { signed_transaction: 'synthetic-sandbox-purchase' });
        assert.equal(sandboxAttempt.status, 400);

        // Bug 2: Revoked purchase cannot grant Plus on another workspace with a free slot.
        const freeSlotWs = await call(provisionPath, null, {});
        assert.equal(freeSlotWs.status, 200);
        const revokedReuse = await call(transaction, freeSlotWs.body.ingest_token, purchase);
        assert.equal(revokedReuse.status, 403);

        // Bug 3: Refund of earlier term (term1) must not revoke renewed current term (term2).
        const termWs = await call(provisionPath, null, {});
        assert.equal((await call(transaction, termWs.body.ingest_token,
            { signed_transaction: 'synthetic-term1' })).status, 200);
        assert.equal((await call(transaction, termWs.body.ingest_token,
            { signed_transaction: 'synthetic-term2' })).status, 200);
        assert.equal((await call(notification, null,
            { signedPayload: 'synthetic-term1-refund-notification' })).status, 200);
        assert.equal((await call(planPath, termWs.body.ingest_token)).body.state, 'plus');

        await SHARD_2.prepare('UPDATE workspaces SET created_at=? WHERE id=?')
            .bind('2000-01-01T00:00:00Z', reset.body.workspace_id).run();
        const free = await call(planPath, reset.body.ingest_token, undefined, '', '', true);
        assert.equal(free.body.state, 'free');
        assert.equal(free.body.paywall_enforced, true);
        const historic = '2001-01-01T12:00:00Z';
        const historicUpload = exportBody({
            metrics: [{ ...metric('old'), start_at: historic, end_at: historic }],
        });
        const skipped = await call(ingestPath, reset.body.ingest_token, historicUpload,
            '', '', true);
        assert.equal(skipped.body.skipped_outside_window, 1);
        assert.equal(await metricsCount(SHARD_2, reset.body.workspace_id), 0);
        assert.equal((await call(ingestPath, reset.body.ingest_token, historicUpload)).status, 200);
        assert.equal(await metricsCount(SHARD_2, reset.body.workspace_id), 1);

        await t.test('Sandbox hosted subscriptions fall back without overriding Production',
            async () => {
                const sandbox = (path, token, body) => call(path, token, body, '', '', false, true);
                const purchase = (token, signed_transaction) =>
                    sandbox(transaction, token, { signed_transaction });
                const productionToken = termWs.body.ingest_token;
                const production = await sandbox(planPath, productionToken);
                assert.equal(production.body.state, 'plus');

                const { body: monthly } = await call(provisionPath, null, {});
                const monthlyPlan = await purchase(
                    monthly.ingest_token, 'synthetic-sandbox-monthly',
                );
                assert.equal(monthlyPlan.status, 200);
                assert.equal(monthlyPlan.body.state, 'plus');
                assert.equal(monthlyPlan.body.paywall_enforced, false);
                assert.equal((await purchase(productionToken, 'synthetic-sandbox-monthly')).status,
                    403);

                const yearly = await purchase(productionToken, 'synthetic-sandbox-yearly');
                assert.equal(yearly.status, 200);
                assert.equal(yearly.body.plus_expires_at, production.body.plus_expires_at);

                const refund = await sandbox(notification, null,
                    { signedPayload: 'synthetic-sandbox-refund-notification' });
                assert.equal(refund.status, 200);
                assert.equal((await sandbox(planPath, monthly.ingest_token)).body.state, 'trial');
                assert.equal((await sandbox(planPath, productionToken)).body.plus_expires_at,
                    production.body.plus_expires_at);

                await DIRECTORY.prepare(
                    "UPDATE entitlements SET expires_at=? WHERE original_transaction_id=? " +
                    "AND environment='Production'",
                ).bind('2000-01-01T00:00:00Z', 'synthetic-term-sub').run();
                const fallback = await sandbox(planPath, productionToken);
                assert.equal(fallback.body.state, 'plus');
                assert(Date.parse(fallback.body.plus_expires_at) >
                    Date.parse(production.body.plus_expires_at));
            });
    });

test('bootstrap and move from the legacy 0005 schema without deleting source data',
    async t => {
        const bindings = ['DB', 'DIRECTORY', 'SHARD_1'];
        const mf = new Miniflare(convertV4MiniflareOptions({
            modules: true, script: 'export default { fetch() { return new Response(); } };',
            compatibilityDate: '2026-11-07',
            d1Databases: Object.fromEntries(bindings.map(name => [name, 'legacy-' + name])),
            outboundService: () => new Response('Network disabled', { status: 502 }),
        }));
        t.after(() => mf.dispose());
        const [DB, DIRECTORY, SHARD_1] = await Promise.all(bindings.map(
            name => mf.getD1Database(name),
        ));
        await Promise.all([migrations(DB, '../migrations/', 5),
            migrations(DIRECTORY, '../directory/'), migrations(SHARD_1, '../migrations/')]);
        const id = 'synthetic-legacy-workspace';
        const device = 'synthetic-legacy-device';
        const batch = 'synthetic-legacy-batch';
        await DB.batch([
            DB.prepare('INSERT INTO workspaces VALUES (?,?,NULL)').bind(id, stamp),
            DB.prepare('INSERT INTO devices VALUES (?,?,?,NULL)').bind(device, stamp, stamp),
            DB.prepare('INSERT INTO workspace_devices VALUES (?,?,?,?,NULL)')
                .bind(id, device, stamp, stamp),
            DB.prepare('INSERT INTO sync_batches VALUES (?,?,?,?,?,1,?,?,?,?,1,0)')
                .bind(id, batch, device, stamp, stamp, 'UTC', 'Synthetic', stamp, stamp),
            DB.prepare('INSERT INTO health_metrics VALUES (?,?,?,?,1,?,?,?,?,NULL,?,?)')
                .bind(id, device, 'synthetic-metric', 'steps', 'count', stamp, stamp,
                    'Synthetic', '{}', batch),
            DB.prepare('INSERT INTO entitlements VALUES (?,?,?,?,?,?,?,?)').bind(
                'synthetic-legacy-transaction', id, product, 'Sandbox', null, null, stamp, stamp,
            ),
        ]);
        await DB.batch([
            DB.prepare('WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL ' +
                'SELECT i+1 FROM seq WHERE i<529) INSERT INTO workspaces ' +
                "SELECT 'synthetic-'||i,?,NULL FROM seq").bind(stamp),
            DB.prepare('INSERT INTO access_tokens SELECT workspace.id||kind,workspace.id,' +
                'kind,workspace.id||kind,?,NULL,NULL FROM workspaces workspace ' +
                "CROSS JOIN (SELECT 'ingest' AS kind UNION ALL SELECT 'agent_read')").bind(stamp),
            DB.prepare('INSERT INTO entitlements SELECT id,id,?,\'Sandbox\',NULL,NULL,?,? ' +
                'FROM workspaces WHERE id<>?').bind(product, stamp, stamp, id),
        ]);
        const start = performance.now();
        await bootstrap(DIRECTORY, DB);
        t.diagnostic(`Bootstrap 530 workspaces / 1,060 tokens / 530 entitlements: ` +
            `${((performance.now() - start) / 1000).toFixed(3)} s (local Miniflare)`);
        for (const [table, count] of [
            ['workspace_routes', 530], ['workspace_billing', 530],
            ['token_routes', 1060], ['entitlements', 530],
        ]) {
            assert.equal(await DIRECTORY.prepare(`SELECT count(*) AS n FROM ${table}`).first('n'),
                count);
        }
        await setRoutingActive(DIRECTORY, true);
        const env = { DB, DIRECTORY, SHARD_1 };
        const drain = async () => {};
        await DIRECTORY.prepare('INSERT INTO workspace_requests VALUES (?,?)')
            .bind(id, 'synthetic-in-flight').run();
        await assert.rejects(moveWorkspace(env, id, 'DB', 'SHARD_1', {
            retainSource: true, drain,
        }), /undrained Worker requests/);
        assert.equal(await routedTo(DIRECTORY, id), 'DB');
        await DIRECTORY.prepare('DELETE FROM workspace_requests WHERE workspace_id=?')
            .bind(id).run();
        await assert.rejects(moveWorkspace(env, id, 'DB', 'SHARD_1', {
            retainSource: true, drain,
            afterVerify() { throw new Error('synthetic interruption'); },
        }), /synthetic interruption/);
        const moved = await moveWorkspace(env, id, 'DB', 'SHARD_1', {
            retainSource: true, drain,
            afterVerify: async () => {
                assert.equal(await routedTo(DIRECTORY, id), 'DB');
                assert.equal(await metricsCount(SHARD_1, id), 1);
            },
        });
        assert.deepEqual(moved.verified.find(row => row.table === 'ingest_deletions'),
            { table: 'ingest_deletions', rows: 0 });
        assert.deepEqual(await moveWorkspace(env, id, 'DB', 'SHARD_1', { retainSource: true }),
            { state: 'complete' });
        assert.equal(await routedTo(DIRECTORY, id), 'SHARD_1');
        assert.equal(await DIRECTORY.prepare('SELECT * FROM workspace_moves').first(), null);
        assert.equal(await metricsCount(DB, id), 1);
        assert.equal(await metricsCount(SHARD_1, id), 1);
        assert.equal((await DB.prepare('SELECT export_id FROM sync_batches').first()).export_id,
            batch);
        assert.equal(await DIRECTORY.prepare('SELECT workspace_id FROM entitlements ' +
            'WHERE workspace_id=?').bind(id).first('workspace_id'), id);
        assert.equal(await SHARD_1.prepare('SELECT workspace_id FROM entitlements').first(), null);
        await setRoutingActive(DIRECTORY, true);
    });

async function seedWorkspace(DB, id, rows) {
    const device = id + '-device', batch = id + '-batch';
    await DB.batch([
        DB.prepare('INSERT INTO workspaces (id,created_at,label) VALUES (?,?,NULL)')
            .bind(id, stamp),
        DB.prepare('INSERT INTO devices (device_id,first_seen_at,last_seen_at,app_version) ' +
            'VALUES (?,?,?,NULL)').bind(device, stamp, stamp),
        DB.prepare('INSERT INTO workspace_devices (workspace_id,device_id,created_at,' +
            'last_seen_at,label) VALUES (?,?,?,?,NULL)').bind(id, device, stamp, stamp),
        DB.prepare('INSERT INTO sync_batches (workspace_id,export_id,device_id,generated_at,' +
            'received_at,schema_version,timezone,source,date_range_start,date_range_end,' +
            "metrics_count,workouts_count) VALUES (?,?,?,?,?,1,'UTC','Synthetic',?,?,?,0)")
            .bind(id, batch, device, stamp, stamp, stamp, stamp, rows),
        DB.prepare('WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq ' +
            'WHERE i<?) INSERT INTO health_metrics (workspace_id,device_id,id,type,value,unit,' +
            'start_at,end_at,source_name,source_bundle_id,metadata,export_id) ' +
            "SELECT ?,?,'metric-'||i,'steps',i,'count',?,?,'Synthetic',NULL,'{}',? FROM seq")
            .bind(rows, id, device, stamp, stamp, batch),
    ]);
}

async function seedStalledMove(DB, DIRECTORY, SHARD_1, id, rows, copiedRows) {
    await seedWorkspace(DB, id, rows);
    await bootstrap(DIRECTORY, DB);
    await setRoutingActive(DIRECTORY, true);
    // Reproduce an interrupted run: the move is recorded, the route is locked and the target
    // holds every earlier table plus a key-ordered prefix of the metrics.
    await DIRECTORY.batch([
        DIRECTORY.prepare("INSERT INTO workspace_moves VALUES (?,'DB','SHARD_1','copy')").bind(id),
        DIRECTORY.prepare("UPDATE workspace_routes SET state='moving' WHERE workspace_id=?")
            .bind(id),
    ]);
    for (const [table, order, limit] of [['workspaces', 'id', -1], ['devices', 'device_id', -1],
        ['workspace_devices', 'device_id', -1], ['sync_batches', 'export_id', -1],
        ['health_metrics', 'device_id,id', copiedRows]]) {
        const scope = table === 'workspaces' ? 'id=?' : table === 'devices'
            ? 'device_id IN (SELECT device_id FROM workspace_devices WHERE workspace_id=?)'
            : 'workspace_id=?';
        const { results } = await DB.prepare(`SELECT * FROM ${table} WHERE ${scope} ` +
            `ORDER BY ${order} LIMIT ?`).bind(id, limit).all();
        await SHARD_1.batch(results.map(row => SHARD_1.prepare(
            `INSERT INTO ${table} (${Object.keys(row).join(',')}) ` +
            `VALUES (${Object.keys(row).map(() => '?').join(',')})`,
        ).bind(...Object.values(row))));
    }
}

test('a retried retained move resumes after the copied prefix and still verifies every row',
    async t => {
        const bindings = ['DB', 'DIRECTORY', 'SHARD_1'];
        const mf = new Miniflare(convertV4MiniflareOptions({
            modules: true, script: 'export default { fetch() { return new Response(); } };',
            compatibilityDate: '2026-11-07',
            d1Databases: Object.fromEntries(bindings.map(name => [name, 'resume-' + name])),
            outboundService: () => new Response('Network disabled', { status: 502 }),
        }));
        t.after(() => mf.dispose());
        const [DB, DIRECTORY, SHARD_1] = await Promise.all(bindings.map(
            name => mf.getD1Database(name),
        ));
        await Promise.all([migrations(DB, '../migrations/'),
            migrations(DIRECTORY, '../directory/'), migrations(SHARD_1, '../migrations/')]);
        await seedStalledMove(DB, DIRECTORY, SHARD_1, 'synthetic-stalled', 300, 120);
        let insertedMetrics = 0;
        const target = {
            prepare(sql) {
                const prepared = SHARD_1.prepare(sql);
                return { bind(...args) {
                    if (sql.startsWith('INSERT INTO health_metrics')) {
                        insertedMetrics += args.length / 12;
                    }
                    return prepared.bind(...args);
                } };
            },
            batch: statements => SHARD_1.batch(statements),
        };
        const env = { DB, DIRECTORY, SHARD_1: target };
        const moved = await moveWorkspace(env, 'synthetic-stalled', 'DB', 'SHARD_1', {
            retainSource: true, drain: async () => {}, pageRows: 16,
        });
        assert.equal(insertedMetrics, 180);
        assert.deepEqual(moved.verified.find(row => row.table === 'health_metrics'),
            { table: 'health_metrics', rows: 300 });
        assert.equal(await routedTo(DIRECTORY, 'synthetic-stalled'), 'SHARD_1');
        assert.equal(await metricsCount(DB, 'synthetic-stalled'), 300);

        await DIRECTORY.prepare("UPDATE shards SET provision=0,writable=0 WHERE binding='DB'")
            .run();
        await setRoutingActive(DIRECTORY, false);
        await DIRECTORY.prepare('UPDATE routing_state SET bootstrapped=0').run();
        await seedStalledMove(DB, DIRECTORY, SHARD_1, 'synthetic-tampered', 50, 20);
        await SHARD_1.prepare("UPDATE health_metrics SET value=-1 WHERE workspace_id=? " +
            "AND id='metric-1'").bind('synthetic-tampered').run();
        await assert.rejects(moveWorkspace({ DB, DIRECTORY, SHARD_1 }, 'synthetic-tampered',
            'DB', 'SHARD_1', { retainSource: true, drain: async () => {}, pageRows: 16 }),
        /Row count or checksum mismatch: health_metrics/);
        assert.equal(await routedTo(DIRECTORY, 'synthetic-tampered'), 'DB');
    });

test('concurrent planned retained moves to two shards each verify and flip', async t => {
    const bindings = ['DB', 'DIRECTORY', 'SHARD_1', 'SHARD_2'];
    const mf = new Miniflare(convertV4MiniflareOptions({
        modules: true, script: 'export default { fetch() { return new Response(); } };',
        compatibilityDate: '2026-11-07',
        d1Databases: Object.fromEntries(bindings.map(name => [name, 'many-' + name])),
        outboundService: () => new Response('Network disabled', { status: 502 }),
    }));
    t.after(() => mf.dispose());
    const env = Object.fromEntries(await Promise.all(bindings.map(
        async name => [name, await mf.getD1Database(name)],
    )));
    await Promise.all([migrations(env.DB, '../migrations/'),
        migrations(env.DIRECTORY, '../directory/'), migrations(env.SHARD_1, '../migrations/'),
        migrations(env.SHARD_2, '../migrations/')]);
    const plan = Array.from({ length: 6 }, (_, i) => ({
        id: `synthetic-many-${i}`, target: i % 2 ? 'SHARD_2' : 'SHARD_1',
    }));
    for (const [i, { id }] of plan.entries()) await seedWorkspace(env.DB, id, 20 + i);
    await bootstrap(env.DIRECTORY, env.DB);
    await setRoutingActive(env.DIRECTORY, true);
    await env.DIRECTORY.prepare("UPDATE shards SET provision=0,writable=0 WHERE binding='DB'")
        .run();
    const { failed, results } = await moveMany(env, plan, 4,
        { options: { drain: async () => {}, pageRows: 8 } });
    assert.equal(failed, false);
    assert.equal(results.length, 6);
    for (const [i, { id, target }] of plan.entries()) {
        assert.equal(await routedTo(env.DIRECTORY, id), target);
        assert.equal(await metricsCount(env[target], id), 20 + i);
        assert.equal(await metricsCount(env.DB, id), 20 + i);
    }
    assert.equal(await env.DIRECTORY.prepare('SELECT * FROM workspace_moves').first(), null);
});

test('the Worker serves health, provisioning and reads with no original DB binding', async t => {
    const bundle = await build({
        stdin: { resolveDir: new URL('..', import.meta.url).pathname, contents: `
            import worker from './src/index.ts';
            export default { fetch(request, env) {
                env = { ...env, PROVISION_LIMITER: ${limiter}, TOKEN_LIMITER: ${limiter},
                    USAGE: { writeDataPoint() {} } };
                return worker.fetch(request, env);
            } };
        ` },
        bundle: true, write: false, format: 'esm', platform: 'browser', logLevel: 'silent',
        plugins: [billingFixtures],
    });
    const bound = ['DIRECTORY', 'SHARD_1', 'SHARD_2'];
    const mf = new Miniflare(convertV4MiniflareOptions({
        modules: true, script: bundle.outputFiles[0].text, compatibilityDate: '2026-11-07',
        d1Databases: Object.fromEntries(bound.map(name => [name, 'retired-' + name])),
        bindings: {
            TOKEN_HASH_SECRET: 'synthetic-retired-secret', MIGRATION_STATE: 'active',
            MINIMUM_APP_VERSION: '1.0', LATEST_APP_VERSION: '1.0.3', PAYWALL_STATE: 'off',
        },
        outboundService: () => new Response('Network disabled', { status: 502 }),
    }));
    t.after(() => mf.dispose());
    const env = Object.fromEntries(await Promise.all(bound.map(
        async name => [name, await mf.getD1Database(name)],
    )));
    await Promise.all([migrations(env.DIRECTORY, '../directory/'),
        migrations(env.SHARD_1, '../migrations/'), migrations(env.SHARD_2, '../migrations/')]);
    await env.DIRECTORY.prepare('UPDATE routing_state SET active=1,bootstrapped=1 WHERE id=1')
        .run();
    const call = async (path, token, body) => {
        const response = await mf.dispatchFetch('https://synthetic.test' + path, {
            method: body === undefined ? 'GET' : 'POST',
            headers: token ? { authorization: 'Bearer ' + token } : {},
            body: body === undefined ? undefined : JSON.stringify(body),
        });
        return { status: response.status, body: await response.json() };
    };
    const health = await call('/health');
    assert.equal(health.status, 200);
    assert.deepEqual(health.body, { ok: true, ready: true, database: true,
        migration_state: 'active' });
    const created = await call('/api/hosted/workspaces', null, { label: 'Synthetic' });
    assert.equal(created.status, 200);
    const shard = await routedTo(env.DIRECTORY, created.body.workspace_id);
    assert.ok(['SHARD_1', 'SHARD_2'].includes(shard));
    assert.equal((await call('/api/agent/metrics', created.body.agent_token)).status, 200);
    // A route left on the retired binding fails closed instead of reaching another database.
    await env.DIRECTORY.prepare("UPDATE workspace_routes SET binding='DB' WHERE workspace_id=?")
        .bind(created.body.workspace_id).run();
    assert.equal((await call('/api/agent/metrics', created.body.agent_token)).status, 503);
});

test('an unexpected error is named in the log but not in the response', async t => {
    const bundle = await build({
        stdin: { resolveDir: new URL('..', import.meta.url).pathname, contents: `
            import worker from './src/index.ts';
            const logs = [];
            console.error = (message, fields) => logs.push({ message, ...fields });
            export default { fetch(request, env) {
                if (new URL(request.url).pathname === '/test/logs') {
                    return Response.json(logs);
                }
                env = { ...env, PROVISION_LIMITER: ${limiter}, TOKEN_LIMITER: ${limiter},
                    USAGE: { writeDataPoint() {} } };
                return worker.fetch(request, env);
            } };
        ` },
        bundle: true, write: false, format: 'esm', platform: 'browser', logLevel: 'silent',
        plugins: [billingFixtures],
    });
    const bound = ['DIRECTORY', 'SHARD_1', 'SHARD_2'];
    const mf = new Miniflare(convertV4MiniflareOptions({
        modules: true, script: bundle.outputFiles[0].text, compatibilityDate: '2026-11-07',
        d1Databases: Object.fromEntries(bound.map(name => [name, 'logged-' + name])),
        bindings: {
            TOKEN_HASH_SECRET: 'synthetic-logged-secret', MIGRATION_STATE: 'active',
            MINIMUM_APP_VERSION: '1.0', LATEST_APP_VERSION: '1.0.3', PAYWALL_STATE: 'off',
        },
        outboundService: () => new Response('Network disabled', { status: 502 }),
    }));
    t.after(() => mf.dispose());
    const env = Object.fromEntries(await Promise.all(bound.map(
        async name => [name, await mf.getD1Database(name)],
    )));
    await Promise.all([migrations(env.DIRECTORY, '../directory/'),
        migrations(env.SHARD_1, '../migrations/'), migrations(env.SHARD_2, '../migrations/')]);
    await env.DIRECTORY.prepare('UPDATE routing_state SET active=1,bootstrapped=1 WHERE id=1')
        .run();
    const created = await (await mf.dispatchFetch('https://synthetic.test/api/hosted/workspaces',
        { method: 'POST', body: JSON.stringify({ label: 'Synthetic' }) })).json();
    const shard = await routedTo(env.DIRECTORY, created.workspace_id);
    await env[shard].prepare('DROP TABLE health_workouts').run();
    const response = await mf.dispatchFetch('https://synthetic.test/api/agent/workouts',
        { headers: { authorization: 'Bearer ' + created.agent_token } });
    assert.equal(response.status, 500);
    assert.deepEqual(await response.json(), { detail: 'Internal server error' });
    const logs = await (await mf.dispatchFetch('https://synthetic.test/test/logs')).json();
    const failed = logs.find(entry => entry.message === 'healthsync_request_failed');
    assert.equal(failed.route, 'workouts');
    assert.equal(failed.status, 500);
    assert.equal(typeof failed.error_name, 'string');
    assert.match(failed.error_message, /no such table/);
    assert.ok(failed.error_message.length <= 200);
});
