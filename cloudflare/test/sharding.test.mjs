// Goal: prove that the Worker runs with only the directory and shard databases bound, and logs
// unexpected errors without leaking them. The operator movers that once lived beside these tests
// are kept off main (MEG-152).
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFile, readdir } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const require = createRequire(new URL('../../web/package.json', import.meta.url));
const { Miniflare, convertV4MiniflareOptions } = require('miniflare');
const { build } = require('esbuild');
const { unstable_splitSqlQuery } = require('wrangler');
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

const routedTo = (db, workspace) => db.prepare(
    'SELECT binding FROM workspace_routes WHERE workspace_id=?',
).bind(workspace).first('binding');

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
