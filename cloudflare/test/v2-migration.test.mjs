// Goal: prove that a workspace moved from a schema 1 shard to a schema 2 shard (MEG-152) serves
// byte-identical API responses, keeps its tokens, keeps the source untouched, and that the move
// resumes after an interruption, stops at a write budget, waits for requests and can be aborted.
// Method: run the Worker in Miniflare with one v1 shard and one v2 shard, write varied records
// through the API, move with the operator mover, and compare every read route before and after.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFile, readdir } from 'node:fs/promises';
import { test } from 'node:test';
import { abortV2Move, encodeId, micros, moveToV2 } from '../scripts/v2-migration.mjs';

const require = createRequire(new URL('../../web/package.json', import.meta.url));
const { Miniflare, convertV4MiniflareOptions } = require('miniflare');
const { build } = require('esbuild');
const { unstable_splitSqlQuery } = require('wrangler');
const limiter = '{ limit: async () => ({ success: true }) }';
// The Worker's own codec, bundled, so that both encoders are checked against one decoder.
const workerCodec = await build({
    entryPoints: [new URL('../src/v2.ts', import.meta.url).pathname],
    bundle: true, write: false, format: 'esm', platform: 'neutral', logLevel: 'silent',
});
const { decodeId, encodeId: workerEncodeId, micros: workerMicros, stamp: decodeStamp } =
    await import('data:text/javascript,' + encodeURIComponent(workerCodec.outputFiles[0].text));
const noDrain = async () => {};

async function migrations(db, path) {
    const folder = new URL(path, import.meta.url);
    for (const name of (await readdir(folder)).filter(name => name.endsWith('.sql')).sort()) {
        const sql = await readFile(new URL(name, folder), 'utf8');
        await db.batch(unstable_splitSqlQuery(sql).map(statement => db.prepare(statement)));
    }
}

async function setup(t) {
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
    });
    const names = ['DIRECTORY', 'SHARD_1', 'SHARD_2'];
    const mf = new Miniflare(convertV4MiniflareOptions({
        modules: true, script: bundle.outputFiles[0].text, compatibilityDate: '2026-10-26',
        d1Databases: Object.fromEntries(names.map(name => [name, 'synthetic-' + name])),
        bindings: { TOKEN_HASH_SECRET: 'synthetic-v2-secret', MIGRATION_STATE: 'active',
            MINIMUM_APP_VERSION: '1.0', LATEST_APP_VERSION: '1.0.3', PAYWALL_STATE: 'off' },
        outboundService: () => new Response('Network disabled', { status: 502 }),
    }));
    t.after(() => mf.dispose());
    const env = Object.fromEntries(await Promise.all(names.map(async name =>
        [name, await mf.getD1Database(name)])));
    await migrations(env.DIRECTORY, '../directory/');
    await migrations(env.SHARD_1, '../migrations/');
    await migrations(env.SHARD_2, '../migrations-v2/');
    await env.DIRECTORY.batch([
        env.DIRECTORY.prepare("DELETE FROM shards WHERE binding IN ('DB','SHARD_2')"),
        env.DIRECTORY.prepare("INSERT INTO shards(binding,provision,writable,schema) " +
            "VALUES ('SHARD_2',0,1,2)"),
        env.DIRECTORY.prepare('UPDATE routing_state SET active=1,bootstrapped=1 WHERE id=1'),
    ]);
    const call = async (path, token, body) => {
        const response = await mf.dispatchFetch('https://synthetic.test' + path, {
            method: body === undefined ? 'GET' : 'POST',
            headers: token ? { authorization: 'Bearer ' + token } : {},
            body: body === undefined ? undefined : JSON.stringify(body),
        });
        return { status: response.status, body: await response.json() };
    };
    return { env, call };
}

const at = (minute, micro = '000001') =>
    `2026-03-08T06:${String(minute).padStart(2, '0')}:00.${micro}Z`;
const upper = 'healthkit:0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0';
const lower = 'healthkit:0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f1';
const metric = (id, minute, extra = {}) => ({
    id, type: 'heart_rate', value: 61.5, unit: 'count/min', start_at: at(minute),
    end_at: at(minute), source_name: 'Synthetic Watch', source_bundle_id: 'com.example.watch',
    metadata: {}, ...extra,
});
const exportBody = (exportId, device, extra) => ({
    device_id: device, export_id: exportId, generated_at: at(50), timezone: 'Asia/Kolkata',
    source: 'synthetic', date_range: { start: at(0), end: at(59) }, metrics: [], ...extra,
});

async function seed(call, label) {
    const created = await call('/api/hosted/workspaces', null, { label });
    assert.equal(created.status, 200);
    const { ingest_token: ingest, agent_token: agent, workspace_id: id } = created.body;
    const metrics = [
        metric(upper, 1, { metadata: { HKMetadataKeyHeartRateMotionContext: '0' } }),
        metric(lower, 2, { source_bundle_id: null }),
        metric('healthkit:aggregate:step_count:2026-03-08', 3, { type: 'step_count',
            unit: 'count', value: 8000, metadata: { aggregation: 'daily_sum',
                aggregation_period: 'day' } }),
        metric('custom-é-😀', 3, { type: 'step_count', unit: 'count', value: 12 }),
        metric('healthkit:not-a-uuid', 3),
        ...Array.from({ length: 9 }, (_, index) => metric(`tie-${index}`, 4)),
        metric('to-delete', 5),
    ];
    const workouts = [{ id: 'healthkit:AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE',
        activity_type: 'running', start_at: at(10), end_at: at(40), duration_seconds: 1800,
        total_energy_kcal: 300.25, active_energy_kcal: 250, distance_meters: 5012.5,
        source_name: 'Synthetic Watch', metadata: { average_heart_rate_bpm: '128.4' } }];
    for (const [body, device] of [[exportBody('export-1', 'device-a', { metrics, workouts }),
        'device-a'], [exportBody('export-2', 'device-b', { metrics: [metric(upper, 6)] }),
        'device-b']]) {
        assert.equal((await call('/api/apple-health/sync', ingest, body)).status, 200, device);
    }
    assert.equal((await call('/api/apple-health/sync', ingest, exportBody('export-3',
        'device-a', { generated_at: at(55),
            deletions: [{ kind: 'metric', id: 'to-delete' }] }))).status, 200);
    return { id, ingest, agent };
}

const reads = ['/api/agent/metrics?limit=500', '/api/agent/metrics?limit=3&offset=2',
    '/api/agent/metrics?type=step_count', '/api/agent/metrics?from=2026-03-08T06:03:00Z',
    '/api/agent/workouts', '/api/agent/syncs', '/api/agent/health-data'];

async function snapshot(call, agent) {
    const result = {};
    for (const path of reads) {
        const response = await call(path, agent);
        assert.equal(response.status, 200, path);
        result[path] = response.body;
    }
    return result;
}

const routedTo = (env, id) => env.DIRECTORY.prepare(
    'SELECT binding,state FROM workspace_routes WHERE workspace_id=?').bind(id).first();
const sourceCount = (env, id) => env.SHARD_1.prepare(
    'SELECT count(*) n FROM health_metrics WHERE workspace_id=?').bind(id).first('n');
const drainSource = env => env.DIRECTORY.prepare(
    "UPDATE shards SET draining=1 WHERE binding='SHARD_1'").run();

test('the v2 codecs round-trip every ID and timestamp form exactly', () => {
    for (const id of [upper, lower, 'custom-é-😀', 'healthkit:aggregate:steps:2026-01-01',
        'healthkit:0F1E2D3C-4B5A-6978-8796-a5b4c3d2e1f0']) {
        const packed = encodeId(id);
        const bytes = packed instanceof Buffer ? Uint8Array.from(packed) : packed;
        assert.deepEqual(workerEncodeId(id), bytes);
        assert.equal(decodeId(bytes), id);
    }
    assert.equal(encodeId(upper).length, 16);
    assert.equal(encodeId(lower).length, 17);
    for (const value of ['2026-03-08T06:30:00.000001Z', '1700-01-01T00:00:00.000000Z',
        '1969-12-31T23:59:59.999999Z', '2250-12-31T23:59:59.999999Z']) {
        assert.equal(micros(value), workerMicros(value));
        assert.equal(decodeStamp(micros(value)), value);
    }
    assert.throws(() => micros('1699-12-31T23:59:59.999999Z'), /Unconvertible row/);
    assert.throws(() => micros('2026-03-08T06:30:00Z'), /Unconvertible row/);
});

test('a moved workspace serves identical responses from v2 and keeps its source', async t => {
    const { env, call } = await setup(t);
    const a = await seed(call, 'Synthetic A');
    const before = await snapshot(call, a.agent);
    const sourceRows = await sourceCount(env, a.id);
    await assert.rejects(moveToV2(env, a.id, 'SHARD_1', 'SHARD_2', { drain: noDrain }),
        /Invalid move bindings/, 'The source must be draining');
    await drainSource(env);
    const budget = { used: 0, limit: Infinity };
    const result = await moveToV2(env, a.id, 'SHARD_1', 'SHARD_2',
        { drain: noDrain, pageRows: 3, budget });
    assert.equal(result.state, 'complete');
    assert.deepEqual(result.verified.map(item => item.rows), [15, 1]);
    assert(budget.used > 0);
    assert.deepEqual(await routedTo(env, a.id), { binding: 'SHARD_2', state: 'active' });
    assert.deepEqual(await snapshot(call, a.agent), before);
    assert.equal(await sourceCount(env, a.id), sourceRows);
    const again = await moveToV2(env, a.id, 'SHARD_1', 'SHARD_2', { drain: noDrain });
    assert.equal(again.state, 'complete');
    const upload = await call('/api/apple-health/sync', a.ingest, exportBody('export-4',
        'device-a', { metrics: [metric('after-move', 20)] }));
    assert.equal(upload.status, 200);
    const after = await call('/api/agent/metrics?limit=1', a.agent);
    assert.equal(after.body.items[0].id, 'after-move');
    assert.equal(await sourceCount(env, a.id), sourceRows, 'New uploads go only to v2');
});

test('an interrupted v2 copy resumes without duplicates and still verifies', async t => {
    const { env, call } = await setup(t);
    const a = await seed(call, 'Synthetic resume');
    const before = await snapshot(call, a.agent);
    await drainSource(env);
    const target = env.SHARD_2;
    let batches = 0;
    const failing = { ...env, SHARD_2: { prepare: sql => target.prepare(sql),
        batch: async statements => {
            if (++batches === 4) throw new Error('Network connection lost');
            return target.batch(statements);
        } } };
    await assert.rejects(moveToV2(failing, a.id, 'SHARD_1', 'SHARD_2',
        { drain: noDrain, pageRows: 3 }), /Network connection lost/);
    assert.deepEqual(await routedTo(env, a.id), { binding: 'SHARD_1', state: 'moving' });
    assert.equal((await call('/api/agent/metrics', a.agent)).status, 503);
    const result = await moveToV2(env, a.id, 'SHARD_1', 'SHARD_2',
        { drain: noDrain, pageRows: 3 });
    assert.equal(result.state, 'complete');
    assert.deepEqual(await snapshot(call, a.agent), before);
});

test('the write budget, request drain and abort keep the workspace on its source', async t => {
    const { env, call } = await setup(t);
    const a = await seed(call, 'Synthetic budget');
    await drainSource(env);
    const skipped = await moveToV2(env, a.id, 'SHARD_1', 'SHARD_2',
        { drain: noDrain, budget: { used: 0, limit: 10 } });
    assert.deepEqual(skipped, { state: 'skipped', reason: 'write budget' });
    assert.deepEqual(await routedTo(env, a.id), { binding: 'SHARD_1', state: 'active' });
    const undrained = moveToV2(env, a.id, 'SHARD_1', 'SHARD_2', { drain: async () => {
        await env.DIRECTORY.prepare("INSERT INTO workspace_requests VALUES (?,'in-flight')")
            .bind(a.id).run();
    } });
    await assert.rejects(undrained, /Workspace has undrained Worker requests/);
    await env.DIRECTORY.prepare('DELETE FROM workspace_requests WHERE workspace_id=?')
        .bind(a.id).run();
    await abortV2Move(env, a.id);
    assert.deepEqual(await routedTo(env, a.id), { binding: 'SHARD_1', state: 'active' });
    assert.equal(await env.SHARD_2.prepare('SELECT count(*) n FROM workspaces WHERE id=?')
        .bind(a.id).first('n'), 0);
    assert.equal((await call('/api/agent/metrics', a.agent)).status, 200);
    const tracked = await call('/api/apple-health/sync', a.ingest, exportBody('export-9',
        'device-a', {}));
    assert.equal(tracked.status, 200);
    assert.equal(await env.DIRECTORY.prepare('SELECT count(*) n FROM workspace_requests')
        .first('n'), 0, 'A draining shard releases each request it records');
});

// The Workflow that runs moves inside Cloudflare, with a fake step that runs each step once.
const moverBundle = await build({
    entryPoints: [new URL('../mover/index.mjs', import.meta.url).pathname],
    bundle: true, write: false, format: 'esm', platform: 'node', logLevel: 'silent',
    plugins: [{ name: 'workflow-stub', setup(build) {
        build.onResolve({ filter: /^cloudflare:workers$/ }, () =>
            ({ path: 'stub', namespace: 'workflow-stub' }));
        build.onLoad({ filter: /.*/, namespace: 'workflow-stub' }, () => ({ contents:
            'export class WorkflowEntrypoint { constructor(ctx, env) { this.env = env; } }' }));
    } }],
});
const { V2Move } = await import('data:text/javascript,' +
    encodeURIComponent(moverBundle.outputFiles[0].text));
const runStep = { do: async (name, options, callback) => (callback ?? options)() };
const runMover = (env, payload) => new V2Move({}, { ...env, MOVE_DRAIN_MS: '0' })
    .run({ payload }, runStep);

test('the mover Workflow moves every workspace on a shard and stops at its write budget',
    async t => {
        const { env, call } = await setup(t);
        const a = await seed(call, 'Synthetic workflow A');
        const b = await seed(call, 'Synthetic workflow B');
        const before = [await snapshot(call, a.agent), await snapshot(call, b.agent)];
        await assert.rejects(runMover(env, { source: 'SHARD_1', target: 'SHARD_9',
            budget: 1000 }), /Invalid move bindings/);
        await assert.rejects(runMover(env, { source: 'SHARD_1', target: 'SHARD_2',
            budget: 0 }), /Invalid write budget/);
        await drainSource(env);
        const stopped = await runMover(env, { source: 'SHARD_1', target: 'SHARD_2', budget: 10 });
        assert.equal(stopped.moved, 0);
        assert.equal(stopped.left, 2);
        assert.equal((await routedTo(env, a.id)).binding, 'SHARD_1');
        const result = await runMover(env, { source: 'SHARD_1', target: 'SHARD_2',
            budget: 1_000_000 });
        assert.deepEqual([result.moved, result.left], [2, 0]);
        assert(result.writes > 0);
        assert.deepEqual(await routedTo(env, a.id), { binding: 'SHARD_2', state: 'active' });
        assert.deepEqual(await routedTo(env, b.id), { binding: 'SHARD_2', state: 'active' });
        assert.deepEqual([await snapshot(call, a.agent), await snapshot(call, b.agent)], before);
        const again = await runMover(env, { source: 'SHARD_1', target: 'SHARD_2',
            budget: 1_000_000 });
        assert.deepEqual([again.moved, again.writes], [0, 0], 'Nothing is left on the source');
    });
