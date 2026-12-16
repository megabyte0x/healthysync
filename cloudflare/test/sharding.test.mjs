import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFile, readdir } from 'node:fs/promises';
import { test } from 'node:test';
import {
    abortMove, bootstrap, moveWorkspace, setRoutingActive,
} from '../scripts/workspace-migration.mjs';

const require = createRequire(new URL('../../web/package.json', import.meta.url));
const { Miniflare, convertV4MiniflareOptions } = require('miniflare');
const { build } = require('esbuild');
const { unstable_splitSqlQuery } = require('wrangler');
const names = ['DB', 'DIRECTORY', 'SHARD_1', 'SHARD_2'];
const limiter = '{ limit: async () => ({ success: true }) }';

async function migrations(db, path) {
    const folder = new URL(path, import.meta.url);
    for (const name of (await readdir(folder)).filter(name => name.endsWith('.sql')).sort()) {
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
                export default { fetch(request, env) {
                    env = { ...env, PROVISION_LIMITER: ${limiter}, TOKEN_LIMITER: ${limiter} };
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
                    return worker.fetch(request, env);
                } };
            ` },
            bundle: true, write: false, format: 'esm', platform: 'browser', logLevel: 'silent',
        });
        const mf = new Miniflare(convertV4MiniflareOptions({
            modules: true, script: bundle.outputFiles[0].text, compatibilityDate: '2026-10-26',
            d1Databases: Object.fromEntries(names.map(name => [name, 'synthetic-' + name])),
            bindings: { TOKEN_HASH_SECRET: 'synthetic-sharding-secret', MIGRATION_STATE: 'active' },
            outboundService: () => new Response('Network disabled', { status: 502 }),
        }));
        t.after(() => mf.dispose());
        const env = Object.fromEntries(await Promise.all(names.map(async name =>
            [name, await mf.getD1Database(name)])));
        const { DB, DIRECTORY, SHARD_1, SHARD_2 } = env;
        await Promise.all([migrations(DIRECTORY, '../directory/'),
            ...[DB, SHARD_1, SHARD_2].map(db => migrations(db, '../migrations/'))]);

        async function call(path, token, body, full = '', appVersion = '') {
            const response = await mf.dispatchFetch('https://synthetic.test' + path, {
                method: body === undefined ? 'GET' : 'POST',
                headers: { ...(token ? { authorization: 'Bearer ' + token } : {}),
                    'X-Synthetic-Full': full,
                    ...(appVersion ? { 'X-App-Version': appVersion } : {}) },
                body: body === undefined ? undefined : JSON.stringify(body),
            });
            return { status: response.status, body: await response.json() };
        }
        const provisionPath = '/api/hosted/workspaces';
        const ingestPath = '/api/apple-health/sync';
        const metricsPath = '/api/agent/metrics';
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

        await setRoutingActive(DIRECTORY, false);
        await DIRECTORY.exec("DELETE FROM workspace_routes; " +
            "UPDATE routing_state SET bootstrapped=0; " +
            "UPDATE shards SET provision=0,writable=0 WHERE binding='DB'; " +
            "UPDATE shards SET provision=1 WHERE binding<>'DB';");
        await bootstrap(DIRECTORY, DB);
        await bootstrap(DIRECTORY, DB);
        assert.equal(await routedTo(DIRECTORY, old.workspace_id), 'DB');
        await setRoutingActive(DIRECTORY, true);
        assert.equal((await call(metricsPath, old.agent_token)).body.items.length, live.length);
        assert.equal((await call(ingestPath, old.ingest_token, exportBody({}))).status, 503);
        assert.equal((await call(provisionPath, null, {}, 'SHARD_1,SHARD_2')).status, 503);
        const fresh = await call(provisionPath, null, {}, 'SHARD_1');
        assert.equal(fresh.status, 200);
        assert.equal(await routedTo(DIRECTORY, fresh.body.workspace_id), 'SHARD_2');
        const freshUpload = exportBody({
            device_id: 'synthetic-new-device', metrics: [metric('new')],
        });
        assert.equal((await call(ingestPath, fresh.body.ingest_token, freshUpload)).status, 200);
        assert.equal(await metricsCount(SHARD_2, fresh.body.workspace_id), 1);
        assert.equal(await metricsCount(DB, fresh.body.workspace_id), 0);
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
    });
