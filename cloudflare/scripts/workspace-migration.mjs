import { createHash } from 'node:crypto';
import { setTimeout } from 'node:timers/promises';

const pageRows = 64;
const deleteRows = 500;
const legacy = 'DB';
const tombstoneSchema =
    "SELECT 1 FROM sqlite_schema WHERE name='ingest_deletions' AND type='table'";
const billingKeys = ['original_transaction_id', 'workspace_id'];
const billingColumns = [...billingKeys, 'product_id', 'environment', 'expires_at', 'revoked_at',
    'signed_at', 'updated_at'];
const tables = [
    ['workspaces', 'id', 'id', 'id created_at label'],
    ['devices', 'device_id', null, 'device_id first_seen_at last_seen_at app_version'],
    ['workspace_devices', 'device_id', 'workspace_id',
        'workspace_id device_id created_at last_seen_at label'],
    ['access_tokens', 'id', 'workspace_id',
        'id workspace_id kind token_hash created_at last_used_at revoked_at'],
    ['sync_batches', 'export_id', 'workspace_id',
        'workspace_id export_id device_id generated_at received_at schema_version timezone ' +
        'source date_range_start date_range_end metrics_count workouts_count'],
    ['health_metrics', 'device_id id', 'workspace_id',
        'workspace_id device_id id type value unit start_at end_at source_name source_bundle_id ' +
        'metadata export_id'],
    ['health_workouts', 'device_id id', 'workspace_id',
        'workspace_id device_id id activity_type start_at end_at duration_seconds ' +
        'total_energy_kcal active_energy_kcal distance_meters source_name source_bundle_id ' +
        'metadata export_id'],
    ['ingest_deletions', 'device_id kind id', 'workspace_id',
        'workspace_id device_id kind id permanent generated_at recreate_export_id'],
].map(([name, keys, scope, columns]) => ({
    name, keys: keys.split(' '), scope, columns: columns.split(' '),
}));

const statement = (db, sql, ...args) => db.prepare(sql).bind(...args);
const first = (db, sql, ...args) => statement(db, sql, ...args).first();
const run = (db, sql, ...args) => statement(db, sql, ...args).run();
const marks = count => Array(count).fill('?').join(',');

async function* pages(db, table, keys, columns, predicate, args, limit = pageRows) {
    const order = keys.join(',');
    const projection = columns.join(',');
    let cursor = [];
    for (;;) {
        const after = !cursor.length ? '' : keys.length === 1 ? ` AND ${order}>?`
            : ` AND (${order})>(${marks(keys.length)})`;
        const query = `SELECT ${projection} FROM ${table} WHERE ${predicate}${after} ` +
            `ORDER BY ${order} LIMIT ${limit}`;
        const sql = columns.includes('metadata')
            ? `WITH candidates AS (${query}), windowed AS (SELECT *, ` +
                `SUM(length(CAST(metadata AS BLOB))+4096) OVER (ORDER BY ${order} ` +
                `ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prior_bytes ` +
                `FROM candidates) SELECT ${projection} FROM windowed ` +
                `WHERE coalesce(prior_bytes,0)<900000 ORDER BY ${order}`
            : query;
        const { results } = await statement(db, sql, ...args, ...cursor).all();
        if (!results.length) return;
        yield results;
        cursor = keys.map(key => results.at(-1)[key]);
    }
}

const locked = async directory => {
    const state = await first(directory,
        'SELECT active,bootstrapped FROM routing_state WHERE id=1');
    if (state?.active !== 0) {
        throw new Error('Directory must be locked and Worker requests drained');
    }
    return state;
};

export async function setRoutingActive(directory, active) {
    if (!active) {
        await run(directory, 'UPDATE routing_state SET active=0 WHERE id=1');
        return;
    }
    const result = await run(directory,
        'UPDATE routing_state SET active=1 WHERE id=1 AND bootstrapped=1 ' +
        'AND NOT EXISTS(SELECT 1 FROM workspace_moves JOIN workspace_routes USING(workspace_id) ' +
        "WHERE phase='copy' AND state='active')");
    if (result.meta.changes !== 1) throw new Error('Bootstrap or workspace move is incomplete');
}

export async function bootstrap(directory, source) {
    if ((await locked(directory)).bootstrapped === 1) return;
    for await (const rows of pages(source, 'workspaces', ['id'], ['id'], '1', [], 256)) {
        const ids = rows.map(row => row.id);
        await directory.batch([
            ...inserts(directory, 'workspace_routes(workspace_id,binding)',
                ids.map(id => [id, legacy])),
            ...inserts(directory, 'billing_workspaces', ids.map(id => [id])),
            ...inserts(directory, 'workspace_billing', ids.map(id => [id, id])),
        ]);
    }
    for await (const rows of pages(source, 'access_tokens', ['token_hash'],
        ['token_hash', 'workspace_id'], '1', [], 256)) {
        await directory.batch(inserts(directory, 'token_routes',
            rows.map(row => [row.token_hash, row.workspace_id]),
            '(token_hash) DO UPDATE SET workspace_id=excluded.workspace_id'));
    }
    await copyBilling(directory, source);
    await run(directory, 'UPDATE routing_state SET bootstrapped=1 WHERE id=1 AND active=0');
}

function inserts(db, table, rows, conflict = ' DO NOTHING') {
    const fields = rows[0].length;
    const limit = Math.floor(100 / fields);
    const batch = [];
    for (let from = 0; from < rows.length; from += limit) {
        const chunk = rows.slice(from, from + limit);
        const placeholders = chunk.map(() => `(${marks(fields)})`).join(',');
        batch.push(statement(db, `INSERT INTO ${table} VALUES ${placeholders} ` +
            `ON CONFLICT${conflict}`, ...chunk.flat()));
    }
    return batch;
}

async function copyBilling(directory, source) {
    const read = db => pages(db, 'entitlements', billingKeys, billingColumns, '1', [], 256);
    const sourceHash = createHash('sha256'), targetHash = createHash('sha256');
    let sourceCount = 0, targetCount = 0;
    for await (const rows of read(source)) {
        addRows(sourceHash, billingColumns, rows);
        sourceCount += rows.length;
        await directory.batch(inserts(directory, `entitlements(${billingColumns.join(',')})`,
            rows.map(row => billingColumns.map(column => row[column]))));
    }
    for await (const rows of read(directory)) {
        addRows(targetHash, billingColumns, rows);
        targetCount += rows.length;
    }
    if (sourceCount !== targetCount || sourceHash.digest('hex') !== targetHash.digest('hex')) {
        throw new Error('Row count or checksum mismatch: entitlements');
    }
}

async function* workspacePages(db, table, id, allowMissingTombstones) {
    if (table.name === 'ingest_deletions' && allowMissingTombstones &&
        !await first(db, tombstoneSchema)) {
        return;
    }
    const scope = table.scope ? `${table.scope}=?` :
        'device_id IN (SELECT device_id FROM workspace_devices WHERE workspace_id=?)';
    yield* pages(db, table.name, table.keys, table.columns, scope, [id]);
}

function addRows(hash, columns, rows) {
    for (const row of rows) {
        const values = columns.map(column => row[column]);
        if (values.some(value => value === undefined ||
            (typeof value === 'number' && !Number.isFinite(value)))) {
            throw new Error('Unrepresentable column value');
        }
        hash.update(JSON.stringify(values)).update('\n');
    }
}

async function fingerprint(db, id) {
    const byTable = new Map();
    for (const table of tables) {
        const hash = createHash('sha256');
        let count = 0;
        for await (const rows of workspacePages(db, table, id, true)) {
            count += rows.length;
            addRows(hash, table.columns, rows);
        }
        byTable.set(table.name, `${count}:${hash.digest('hex')}`);
    }
    if (!byTable.get('workspaces').startsWith('1:')) {
        throw new Error('Source workspace is missing');
    }
    return byTable;
}

function assertUnchanged(before, table, after) {
    if (before.get(table) !== after) throw new Error(`Source changed while locking: ${table}`);
}

async function copyAndVerify(source, target, id, fromLegacy, drained) {
    const expected = new Map();
    const verified = [];
    for (const table of tables) {
        const sourceHash = createHash('sha256');
        let copied = 0;
        const isDevice = table.name === 'devices';
        const onConflict = isDevice
            ? 'ON CONFLICT(device_id) DO UPDATE SET first_seen_at=excluded.first_seen_at,' +
                'last_seen_at=excluded.last_seen_at,app_version=excluded.app_version ' +
                'WHERE NOT EXISTS (SELECT 1 FROM workspace_devices ' +
                'WHERE device_id=excluded.device_id AND workspace_id<>?)'
            : 'ON CONFLICT DO NOTHING';
        const insert = `INSERT INTO ${table.name} (${table.columns.join(',')}) ` +
            `VALUES (${marks(table.columns.length)}) ${onConflict}`;
        for await (const rows of workspacePages(source, table, id, fromLegacy)) {
            addRows(sourceHash, table.columns, rows);
            copied += rows.length;
            await target.batch(rows.map(row => statement(target, insert,
                ...table.columns.map(column => row[column]), ...(isDevice ? [id] : []))));
        }
        const digest = sourceHash.digest('hex');
        if (drained) assertUnchanged(drained, table.name, `${copied}:${digest}`);
        expected.set(table.name, { copied, digest });
    }
    for (const table of tables) {
        const { copied, digest } = expected.get(table.name);
        const targetHash = createHash('sha256');
        let checked = 0;
        for await (const rows of workspacePages(target, table, id, false)) {
            addRows(targetHash, table.columns, rows);
            checked += rows.length;
        }
        if (copied !== checked || digest !== targetHash.digest('hex') ||
            (table.name === 'workspaces' && copied !== 1)) {
            throw new Error(`Row count or checksum mismatch: ${table.name}`);
        }
        verified.push({ table: table.name, rows: checked });
    }
    return verified;
}

async function clean(db, id, preserveIdentity, allowMissingTombstones = false) {
    for (const table of ['ingest_deletions', 'health_workouts', 'health_metrics', 'sync_batches']) {
        if (table === 'ingest_deletions' && allowMissingTombstones &&
            !await first(db, tombstoneSchema)) {
            continue;
        }
        for (;;) {
            const result = await run(db, `DELETE FROM ${table} WHERE rowid IN ` +
                `(SELECT rowid FROM ${table} WHERE workspace_id=? LIMIT ${deleteRows})`, id);
            if (!result.meta.changes) break;
        }
    }
    if (!preserveIdentity) await run(db, 'DELETE FROM workspaces WHERE id=?', id);
}

async function moveState(env, id, source, target, online = false) {
    const directory = env.DIRECTORY;
    const state = online
        ? await first(directory, 'SELECT bootstrapped FROM routing_state WHERE id=1')
        : await locked(directory);
    if (state?.bootstrapped !== 1) throw new Error('Bootstrap required');
    if (source === target || target === legacy ||
        !Object.hasOwn(env, source) || !Object.hasOwn(env, target) ||
        !await first(directory, 'SELECT 1 FROM shards WHERE binding=? AND writable=1', target)) {
        throw new Error('Invalid move bindings');
    }
    const route = await first(directory,
        'SELECT binding,state FROM workspace_routes WHERE workspace_id=?', id);
    const move = await first(directory,
        'SELECT source,target,phase FROM workspace_moves WHERE workspace_id=?', id);
    if (!route || (!online && route.state === 'moving') ||
        (move && (move.source !== source || move.target !== target)) ||
        route.binding !== (move?.phase === 'cleanup' ? target : source) &&
        !(route.binding === target && !move)) {
        throw new Error('Workspace route or recorded move does not match');
    }
    return { directory, route, move };
}

export async function moveWorkspace(env, id, source, target,
    { afterVerify, afterFlip, retainSource = false, drain = waitForDrain } = {}) {
    if (retainSource) return moveRetainingSource(env, id, source, target, drain, afterVerify,
        afterFlip);
    const { directory, route, move } = await moveState(env, id, source, target);
    if (route.binding === target && !move) return { state: 'complete' };
    let verified;
    if (move?.phase !== 'cleanup') {
        if (!move) {
            if (await first(env[target], 'SELECT 1 FROM workspaces WHERE id=?', id)) {
                throw new Error('Destination already has an untracked workspace');
            }
            await run(directory,
                "INSERT INTO workspace_moves VALUES (?,?,?,'copy')", id, source, target);
        }
        verified = await copyAndVerify(env[source], env[target], id, source === legacy);
        await afterVerify?.();
        await directory.batch([
            statement(directory,
                'UPDATE workspace_routes SET binding=? WHERE workspace_id=? AND binding=?',
                target, id, source),
            statement(directory, "UPDATE workspace_moves SET phase='cleanup' WHERE workspace_id=?",
                id),
        ]);
        await afterFlip?.();
    }
    await clean(env[source], id, source === legacy, source === legacy);
    await run(directory,
        "DELETE FROM workspace_moves WHERE workspace_id=? AND phase='cleanup'", id);
    return { state: 'complete', verified };
}

const waitForDrain = () => setTimeout(120_000);

async function checkDrained(directory, id) {
    if (await first(directory, 'SELECT 1 FROM workspace_requests WHERE workspace_id=? LIMIT 1',
        id)) {
        throw new Error('Workspace has undrained Worker requests');
    }
}

async function moveRetainingSource(env, id, source, target, drain, afterVerify, afterFlip) {
    if (source !== legacy) throw new Error('Retained cutover moves must originate on DB');
    const { directory, route, move } = await moveState(env, id, source, target, true);
    if (route.binding === target && !move) return { state: 'complete' };
    if (move?.phase === 'cleanup') {
        throw new Error('Cannot retain source for a move already in cleanup');
    }
    if (move && route.state !== 'moving') {
        throw new Error('Cannot retain source for a move not locked per workspace');
    }
    if (!await first(directory, "SELECT 1 FROM shards WHERE binding='DB' AND writable=0")) {
        throw new Error('Original shard must not be writable');
    }
    if (!move && await first(env[target], 'SELECT 1 FROM workspaces WHERE id=?', id)) {
        throw new Error('Destination already has an untracked workspace');
    }
    const before = await fingerprint(env[source], id);
    if (!move) {
        await directory.batch([
            statement(directory, "INSERT INTO workspace_moves VALUES (?,?,?,'copy')",
                id, source, target),
            statement(directory, "UPDATE workspace_routes SET state='moving' WHERE workspace_id=?",
                id),
        ]);
    }
    await drain();
    await checkDrained(directory, id);
    const drained = await fingerprint(env[source], id);
    for (const [table, value] of drained) assertUnchanged(before, table, value);
    const verified = await copyAndVerify(env[source], env[target], id, true, drained);
    await afterVerify?.();
    const [flipped] = await directory.batch([
        statement(directory, "UPDATE workspace_routes SET binding=?,state='active' " +
            "WHERE workspace_id=? AND binding=? AND state='moving'", target, id, source),
        statement(directory, "DELETE FROM workspace_moves WHERE workspace_id=? AND phase='copy' " +
            'AND EXISTS(SELECT 1 FROM workspace_routes WHERE workspace_id=? AND binding=? ' +
            "AND state='active')", id, id, target),
    ]);
    if (flipped.meta.changes !== 1) {
        throw new Error('Workspace route or recorded move does not match');
    }
    await afterFlip?.();
    return { state: 'complete', verified };
}

export async function unlockWorkspace(env, id) {
    const move = await first(env.DIRECTORY,
        'SELECT source,target,phase FROM workspace_moves WHERE workspace_id=?', id);
    if (move?.source !== legacy || move.phase !== 'copy') {
        throw new Error('No pending retained move to unlock');
    }
    const { directory, route } = await moveState(env, id, move.source, move.target, true);
    if (route.binding !== legacy || route.state !== 'moving') {
        throw new Error('Cannot abort after routing has changed');
    }
    await checkDrained(directory, id);
    await clean(env[move.target], id, false);
    await directory.batch([
        statement(directory,
            "UPDATE workspace_routes SET state='active' WHERE workspace_id=?", id),
        statement(directory, "DELETE FROM workspace_moves WHERE workspace_id=? AND phase='copy'",
            id),
    ]);
}

export async function abortMove(env, id, source, target) {
    const { directory, route, move } = await moveState(env, id, source, target);
    if (route.binding !== source) throw new Error('Cannot abort after routing has changed');
    if (!move) return;
    await clean(env[target], id, false);
    await run(directory, "DELETE FROM workspace_moves WHERE workspace_id=? AND phase='copy'", id);
}
