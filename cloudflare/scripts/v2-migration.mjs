import { createHash } from 'node:crypto';
import {
    addRows, assertUnchanged, checkDrained, copyTable, fingerprint, first, run, statement, tables,
    waitForDrain, workspacePages,
} from './workspace-migration.mjs';

// Moves one workspace from a schema 1 shard to a schema 2 shard (MEG-152), keeping the source.
// It uses the retained-move protocol: lock the workspace, wait for admitted requests to finish,
// fingerprint the source twice, copy, verify every row, then flip the route. Health rows are
// encoded here; verification decodes the copy in SQL, independently of this encoder, and
// compares a digest of every row with the source.

const pageRowsDefault = 2000;
const batchStatementsMax = 50;
const parametersMax = 100;
// One table row plus one row in each of the four indexes on a v2 health table.
export const writesPerHealthRow = 5;
const microsMin = Date.UTC(1700, 0, 1) * 1000;
const microsMax = Date.UTC(2251, 0, 1) * 1000 - 1;
const small = tables.filter(table => !table.name.startsWith('health_'));
const health = tables.filter(table => table.name.startsWith('health_'));

const storedTimestamp = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})\.(\d{6})Z$/;
const upperUuid =
    /^healthkit:([0-9A-F]{8})-([0-9A-F]{4})-([0-9A-F]{4})-([0-9A-F]{4})-([0-9A-F]{12})$/;
const lowerUuid =
    /^healthkit:([0-9a-f]{8})-([0-9a-f]{4})-([0-9a-f]{4})-([0-9a-f]{4})-([0-9a-f]{12})$/;

// The same encoding as src/v2.ts. A value it cannot encode exactly stops the move.
export function micros(value) {
    const match = typeof value === 'string' ? storedTimestamp.exec(value) : null;
    if (!match) throw new Error('Unconvertible row');
    const result = Date.parse(match[1] + 'Z') * 1000 + Number(match[2]);
    if (!Number.isSafeInteger(result) || result < microsMin || result > microsMax) {
        throw new Error('Unconvertible row');
    }
    return result;
}

export function encodeId(id) {
    const upper = upperUuid.exec(id);
    if (upper) return Buffer.from(upper.slice(1).join(''), 'hex');
    const lower = lowerUuid.exec(id);
    if (lower) {
        return Buffer.concat([Buffer.from([1]), Buffer.from(lower.slice(1).join(''), 'hex')]);
    }
    return id;
}

// Decodes a v2 health row in SQL, exactly as the health_metrics_v1 view does.
const decodedId = "CASE typeof(r.rid) WHEN 'text' THEN r.rid WHEN 'blob' THEN 'healthkit:'||" +
    'CASE length(r.rid) WHEN 16 THEN ' + dashed('hex(r.rid)') + ' ELSE lower(' +
    dashed('hex(substr(r.rid,2))') + ') END END';
function dashed(hex) {
    return [[1, 8], [9, 4], [13, 4], [17, 4], [21, 12]]
        .map(([from, length]) => `substr(${hex},${from},${length})`).join("||'-'||");
}
function decodedStamp(column) {
    const fraction = `((${column}%1000000)+1000000)%1000000`;
    return `strftime('%Y-%m-%dT%H:%M:%S',(${column}-${fraction})/1000000,'unixepoch')||'.'||` +
        `printf('%06d',${fraction})||'Z'`;
}
const decodedSource = "o.name,CASE WHEN o.has_bundle=1 THEN o.bundle_id END," +
    "coalesce(r.metadata,'{}'),s.export_id";
const decoded = {
    health_metrics: `w.id,d.device_id,${decodedId},t.value,r.value,u.value,` +
        `${decodedStamp('r.start_at')},${decodedStamp('r.end_at')},${decodedSource}`,
    health_workouts: `w.id,d.device_id,${decodedId},t.value,${decodedStamp('r.start_at')},` +
        `${decodedStamp('r.end_at')},r.duration_seconds,r.total_energy_kcal,` +
        `r.active_energy_kcal,r.distance_meters,${decodedSource}`,
};
const nameColumns = { health_metrics: ['type', 'unit'], health_workouts: ['activity_type'] };

// An order-independent digest: the count and the sum of each row's SHA-256, modulo 2^256.
// The source is read in its key order and the copy in its own, so the digests must not
// depend on order.
class Multiset {
    count = 0;
    sum = 0n;
    add(values) {
        const hash = createHash('sha256').update(JSON.stringify(values)).digest('hex');
        this.sum = (this.sum + BigInt('0x' + hash)) % (1n << 256n);
        this.count++;
    }
    get value() {
        return `${this.count}:${this.sum.toString(16)}`;
    }
}

function rowValues(columns, row) {
    return columns.map(column => row[column]);
}

async function batchAll(target, statements, budget) {
    for (let from = 0; from < statements.length; from += batchStatementsMax) {
        const results = await target.batch(statements.slice(from, from + batchStatementsMax));
        for (const result of results) budget.used += result.meta.rows_written ?? 0;
    }
}

class Names {
    constructor(target, id, budget) {
        Object.assign(this, { target, id, budget, words: new Map(), sources: new Map(),
            devices: new Map(), batches: new Map() });
    }

    async load() {
        const workspace = await first(this.target, 'SELECT wk FROM workspaces WHERE id=?', this.id);
        if (!workspace) throw new Error('Source workspace is missing');
        this.wk = workspace.wk;
        const { results } = await statement(this.target,
            'SELECT d.dev,d.device_id FROM devices d JOIN workspace_devices w USING(device_id) ' +
            'WHERE w.workspace_id=?', this.id).all();
        for (const row of results) this.devices.set(row.device_id, row.dev);
        let after = '';
        for (;;) {
            const page = (await statement(this.target, 'SELECT export_id,batch FROM sync_batches ' +
                'WHERE workspace_id=? AND export_id>? ORDER BY export_id LIMIT 5000', this.id,
                after).all()).results;
            for (const row of page) this.batches.set(row.export_id, row.batch);
            if (page.length < 5000) break;
            after = page.at(-1).export_id;
        }
    }

    // Inserts any new names, then reads their keys.
    async prepare(rows, columns) {
        const words = [...new Set(rows.flatMap(row => columns.map(column => row[column])))]
            .filter(word => !this.words.has(word));
        const sources = new Map();
        for (const row of rows) {
            const key = JSON.stringify([row.source_name, row.source_bundle_id]);
            if (!this.sources.has(key)) sources.set(key, row);
        }
        const inserts = [];
        for (let from = 0; from < words.length; from += parametersMax) {
            const part = words.slice(from, from + parametersMax);
            inserts.push(statement(this.target, 'INSERT OR IGNORE INTO strings(value) VALUES ' +
                part.map(() => '(?)').join(','), ...part));
        }
        for (const row of sources.values()) {
            inserts.push(statement(this.target, 'INSERT OR IGNORE INTO sources(name,has_bundle,' +
                'bundle_id) VALUES (?,?,?)', row.source_name, row.source_bundle_id === null ? 0 : 1,
                row.source_bundle_id ?? ''));
        }
        if (inserts.length) await batchAll(this.target, inserts, this.budget);
        for (const word of words) {
            const found = await first(this.target, 'SELECT sid FROM strings WHERE value=?', word);
            this.words.set(word, found.sid);
        }
        for (const [key, row] of sources) {
            const found = await first(this.target, 'SELECT src FROM sources WHERE name=? AND ' +
                'has_bundle=? AND bundle_id=?', row.source_name,
                row.source_bundle_id === null ? 0 : 1, row.source_bundle_id ?? '');
            this.sources.set(key, found.src);
        }
    }

    encode(table, row) {
        const dev = this.devices.get(row.device_id);
        const batch = this.batches.get(row.export_id);
        const src = this.sources.get(JSON.stringify([row.source_name, row.source_bundle_id]));
        if (dev === undefined || batch === undefined || src === undefined) {
            throw new Error('Unconvertible row');
        }
        const metadata = row.metadata === '{}' ? null : row.metadata;
        const head = [this.wk, dev, encodeId(row.id)];
        if (table === 'health_metrics') {
            return [...head, this.words.get(row.type), row.value, this.words.get(row.unit),
                micros(row.start_at), micros(row.end_at), src, metadata, batch];
        }
        return [...head, this.words.get(row.activity_type), micros(row.start_at),
            micros(row.end_at), row.duration_seconds, row.total_energy_kcal,
            row.active_energy_kcal, row.distance_meters, src, metadata, batch];
    }
}

const healthColumns = {
    health_metrics: 'wk,dev,rid,type,value,unit,start_at,end_at,src,metadata,batch',
    health_workouts: 'wk,dev,rid,activity_type,start_at,end_at,duration_seconds,' +
        'total_energy_kcal,active_energy_kcal,distance_meters,src,metadata,batch',
};

async function copyHealth(source, target, table, id, names, limit, budget) {
    const ordered = createHash('sha256');
    const multiset = new Multiset();
    const columns = healthColumns[table.name];
    const width = columns.split(',').length;
    const perStatement = Math.floor(parametersMax / width);
    for await (const rows of workspacePages(source, table, id, false, limit)) {
        addRows(ordered, table.columns, rows);
        for (const row of rows) multiset.add(rowValues(table.columns, row));
        await names.prepare(rows, nameColumns[table.name]);
        const encoded = rows.map(row => names.encode(table.name, row));
        const statements = [];
        for (let from = 0; from < encoded.length; from += perStatement) {
            const part = encoded.slice(from, from + perStatement);
            const marks = part.map(() => `(${Array(width).fill('?').join(',')})`).join(',');
            // A rerun after an interruption skips rows already copied, and writes nothing.
            statements.push(statement(target, `INSERT INTO ${table.name} (${columns}) VALUES ` +
                `${marks} ON CONFLICT DO NOTHING`, ...part.flat()));
        }
        await batchAll(target, statements, budget);
    }
    return { ordered: `${multiset.count}:${ordered.digest('hex')}`, multiset: multiset.value };
}

async function verifyHealth(target, table, wk, limit) {
    const multiset = new Multiset();
    const words = table.name === 'health_metrics'
        ? 'JOIN strings t ON t.sid=r.type JOIN strings u ON u.sid=r.unit'
        : 'JOIN strings t ON t.sid=r.activity_type';
    let cursor = null;
    for (;;) {
        const after = cursor ? ' AND (r.dev,r.rid)>(?,?)' : '';
        const results = await statement(target,
            `SELECT ${decoded[table.name]},r.dev,r.rid FROM ${table.name} r ` +
            'JOIN workspaces w ON w.wk=r.wk JOIN devices d ON d.dev=r.dev ' +
            `${words} JOIN sources o ON o.src=r.src JOIN sync_batches s ON s.batch=r.batch ` +
            `WHERE r.wk=?${after} ORDER BY r.dev,r.rid LIMIT ${limit}`,
            wk, ...(cursor ?? [])).raw();
        for (const row of results) multiset.add(row.slice(0, table.columns.length));
        if (results.length < limit) break;
        const last = results.at(-1);
        cursor = [last.at(-2), Array.isArray(last.at(-1)) ? Buffer.from(last.at(-1))
            : last.at(-1)];
    }
    return multiset.value;
}

async function copyAndVerifyV2(source, target, id, drained, limit, budget) {
    for (const table of small) {
        const { copied, digest } = await copyTable(source, target, table, id, false, limit);
        assertUnchanged(drained, table.name, `${copied}:${digest}`);
    }
    for (const table of small) {
        const hash = createHash('sha256');
        let checked = 0;
        for await (const rows of workspacePages(target, table, id, false, limit)) {
            addRows(hash, table.columns, rows);
            checked += rows.length;
        }
        assertUnchanged(drained, table.name, `${checked}:${hash.digest('hex')}`);
    }
    const names = new Names(target, id, budget);
    await names.load();
    const verified = [];
    for (const table of health) {
        const copied = await copyHealth(source, target, table, id, names, limit, budget);
        assertUnchanged(drained, table.name, copied.ordered);
        const checked = await verifyHealth(target, table, names.wk, limit);
        if (checked !== copied.multiset) {
            throw new Error(`Row count or checksum mismatch: ${table.name}`);
        }
        verified.push({ table: table.name, rows: Number(checked.split(':')[0]) });
    }
    return verified;
}

async function shardSchema(directory, binding) {
    return first(directory, 'SELECT schema,writable,draining FROM shards WHERE binding=?',
        binding);
}

async function v2MoveState(env, id, source, target) {
    const directory = env.DIRECTORY;
    const from = await shardSchema(directory, source);
    const to = await shardSchema(directory, target);
    if (!Object.hasOwn(env, source) || !Object.hasOwn(env, target) || from?.schema !== 1 ||
        from.draining !== 1 || to?.schema !== 2 || to.writable !== 1) {
        throw new Error('Invalid move bindings');
    }
    const route = await first(directory,
        'SELECT binding,state FROM workspace_routes WHERE workspace_id=?', id);
    const move = await first(directory,
        'SELECT source,target,phase FROM workspace_moves WHERE workspace_id=?', id);
    if (!route || (move && (move.source !== source || move.target !== target ||
        move.phase !== 'copy' || route.state !== 'moving')) ||
        (route.binding !== source && !(route.binding === target && !move))) {
        throw new Error('Workspace route or recorded move does not match');
    }
    return { directory, route, move };
}

// Estimated rows written to copy a workspace, from a source fingerprint.
export function estimatedWrites(prints) {
    let writes = 0;
    for (const [table, value] of prints) {
        const rows = Number(value.split(':')[0]);
        writes += rows * (table.startsWith('health_') ? writesPerHealthRow : 3);
    }
    return writes;
}

export async function moveToV2(env, id, source, target,
    { drain = waitForDrain, afterVerify, afterFlip, pageRows = pageRowsDefault,
        budget = { used: 0, limit: Infinity } } = {}) {
    const { directory, route, move } = await v2MoveState(env, id, source, target);
    if (route.binding === target && !move) return { state: 'complete' };
    if (!move && await first(env[target], 'SELECT 1 FROM workspaces WHERE id=?', id)) {
        throw new Error('Destination already has an untracked workspace');
    }
    const before = await fingerprint(env[source], id, pageRows);
    if (budget.used + estimatedWrites(before) > budget.limit) {
        return { state: 'skipped', reason: 'write budget' };
    }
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
    const drained = await fingerprint(env[source], id, pageRows);
    for (const [table, value] of drained) assertUnchanged(before, table, value);
    const verified = await copyAndVerifyV2(env[source], env[target], id, drained, pageRows,
        budget);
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
    return { state: 'complete', verified, writes: budget.used };
}

// Abandons an unflipped v2 move: the workspace stays on its source, and its partial copy is
// removed from the target. The source is never changed.
export async function abortV2Move(env, id) {
    const move = await first(env.DIRECTORY,
        'SELECT source,target,phase FROM workspace_moves WHERE workspace_id=?', id);
    if (!move || move.phase !== 'copy') throw new Error('No pending retained move to unlock');
    const { directory, route } = await v2MoveState(env, id, move.source, move.target);
    if (route.binding !== move.source || route.state !== 'moving') {
        throw new Error('Cannot abort after routing has changed');
    }
    await checkDrained(directory, id);
    await run(env[move.target], 'DELETE FROM workspaces WHERE id=?', id);
    await directory.batch([
        statement(directory, "UPDATE workspace_routes SET state='active' WHERE workspace_id=?",
            id),
        statement(directory, "DELETE FROM workspace_moves WHERE workspace_id=? AND phase='copy'",
            id),
    ]);
}
