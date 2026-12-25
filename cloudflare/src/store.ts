import { assert } from './assert';
import { SourceCollation } from './collation';
import { LocalDates, Summaries } from './summaries';
import { SummaryCache } from './summary-cache';
import {
    checkText, decodeId, encodeId, encodeMetadata, micros, sourceValues, stamp, v2Sql,
} from './v2';

// The Store owns every D1 query of the hosted API. Each request gets its own Store, which counts
// the statements, rows and bytes the request uses, so that every request stays within the fixed
// capacity below and the Worker can log what it used.

export type Row = Record<string, any>;
export type Kind = 'ingest' | 'agent_read';
export type Table = 'health_metrics' | 'health_workouts' | 'sync_batches';
export type Auth = {
    hash: string;
    kind: Kind;
    workspaceId: string;
};

// An HttpError is an operating error: the client sees its status and its message.
export class HttpError extends Error {
    constructor(public status: number, message: string, public extra?: Row) {
        super(message);
    }
}

// The capacity of one request. Tests lower these values at runtime to exercise each limit, so
// code reads them when it runs rather than copying them at module load.
export const capacity = {
    requestBytes: 8 * 1024 * 1024,
    requestItems: 10000,
    responseBytes: 8 * 1024 * 1024,
    pageRows: 5000,
    tieKeys: 150000,
    tieBytes: 16 * 1024 * 1024,
    summaryRows: 300000,
    groups: 50000,
    groupBytes: 8 * 1024 * 1024,
    devices: 10000,
    statements: 1000,
};

// D1 rejects a statement with more than 100 bound values.
const bindingsCountMax = 100;
// The source wrote records in chunks of 100, and duplicate counts and the duplicate ID check
// follow those chunks.
const sourceChunkRows = 100;
// A duplicate count binds the workspace and the device beside its IDs.
const duplicateIdsPerStatementMax = 98;
// A deletion tombstone binds six values beside its IDs.
const deletionIdsPerStatementMax = 94;
const tombstoneBindingsCount = 6;
const listLimitDefault = 100;
const listLimitMin = 1;
const listLimitMax = 500;
const listOffsetMax = 100000;
const catalogValuesMax = 5000;
// Schema versions are stored in a 32-bit integer column in the source.
const schemaVersionMin = -2147483648;
const schemaVersionMax = 2147483647;
// Every node of a JSON value takes at least one byte of the request, so a value parsed from a
// request never has more nodes than the request has bytes.
const unicodeNodesMax = capacity.requestBytes;
// A stored timestamp is 'YYYY-MM-DDTHH:MM:SS.ffffffZ'.
const timestampLength = 27;

assert(deletionIdsPerStatementMax + tombstoneBindingsCount <= bindingsCountMax, 'Tombstone fits');
assert(duplicateIdsPerStatementMax + 2 <= bindingsCountMax, 'Duplicate count fits');
assert(duplicateIdsPerStatementMax <= sourceChunkRows, 'Duplicate chunks split source chunks');
assert(capacity.pageRows <= capacity.tieKeys, 'A tie page fits the tie capacity');
assert(capacity.pageRows <= capacity.summaryRows, 'A summary page fits the scan capacity');
assert(listLimitMax < capacity.pageRows, 'A list page fits one read page');
assert(listLimitMin <= listLimitDefault, 'The default list limit is within bounds');
assert(listLimitDefault <= listLimitMax, 'The default list limit is within bounds');

const internalErrorMessage = 'Internal server error';
const resultCapacityMessage = 'Result capacity exceeded; narrow the requested range';
const orderingCapacityMessage = 'Ordering capacity exceeded; narrow the requested range';
const paginationChangedMessage = 'Data changed during pagination; retry';
const invalidTokenMessage = 'Invalid bearer token';
const summaryCapacityMessage = 'Summary capacity exceeded; narrow the requested range';
const summaryScanCapacityMessage = 'Summary scan capacity exceeded; narrow the requested range';

function withinIngestWindow(row: Row, start: string): boolean {
    try {
        return timestamp(row.start_at) >= start;
    } catch {
        return true;
    }
}

// A timestamp has a date, a time, up to six fraction digits and an explicit offset.
const timestampPattern =
    /^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.(\d{1,6}))?(Z|[+-]\d{2}:\d{2})$/;

export function timestamp(value: unknown): string {
    if (typeof value !== 'string') {
        throw new HttpError(400, 'Invalid timestamp');
    }
    const match = timestampPattern.exec(value);
    if (!match) {
        throw new HttpError(400, 'Unsupported timestamp syntax');
    }
    const [, date, time, fraction, offset] = match;
    // Parse the wall time as UTC first, so that an impossible date such as February 30 is
    // rejected instead of rolled over.
    const local = new Date(`${date}T${time}Z`);
    if (Number.isNaN(local.getTime())) {
        throw new HttpError(400, 'Invalid timestamp');
    }
    if (local.toISOString().slice(0, 19) !== `${date}T${time}`) {
        throw new HttpError(400, 'Invalid timestamp');
    }
    if (date.startsWith('0000')) {
        throw new HttpError(400, 'Invalid timestamp');
    }
    const whole = new Date(`${date}T${time}${offset}`);
    if (Number.isNaN(whole.getTime())) {
        throw new HttpError(400, 'Invalid timestamp');
    }
    return whole.toISOString().slice(0, 19) + '.' + (fraction ?? '').padEnd(6, '0') + 'Z';
}

// Stored timestamps keep six fraction digits; the wire format trims trailing zeros and spells
// UTC as +00:00, as PostgreSQL did.
export function wireTimestamp(value: string) {
    return value
        .replace(/(\.\d*?[1-9])0+Z$/, '$1Z')
        .replace(/\.0+Z$/, 'Z')
        .replace(/Z$/, '+00:00');
}

export function now() {
    const result = timestamp(new Date().toISOString());
    assert(result.length === timestampLength, 'The current time has a four-digit year');
    assert(result.endsWith('Z'), 'Stored timestamps are in UTC');
    return result;
}

export function required(value: unknown, field: string): string {
    if (typeof value !== 'string') {
        throw new HttpError(400, `Missing ${field}`);
    }
    if (!value.trim()) {
        throw new HttpError(400, `Missing ${field}`);
    }
    return value;
}

export function record(value: unknown): value is Row {
    if (typeof value !== 'object') {
        return false;
    }
    if (value === null) {
        return false;
    }
    return !Array.isArray(value);
}

export function nullableNumber(value: unknown) {
    if (value === undefined || value === null) {
        return null;
    }
    const number = Number(value);
    return Number.isFinite(number) ? number : null;
}

// PostgreSQL JSONB and text reject lone UTF-16 surrogates, so the hosted API rejects them too.
// The u flag makes a well-formed surrogate pair one code point outside this range.
const loneSurrogatePattern = /[\uD800-\uDFFF]/u;

// Walks a JSON value with an explicit stack instead of recursion, so that a deeply nested
// request cannot exhaust the call stack.
function postgresUnicode(value: unknown): void {
    const pending: unknown[] = [value];
    let visited = 0;
    while (pending.length > 0) {
        visited++;
        if (visited > unicodeNodesMax) {
            throw new HttpError(500, internalErrorMessage);
        }
        const item = pending.pop();
        if (typeof item === 'string') {
            if (loneSurrogatePattern.test(item)) {
                throw new HttpError(500, internalErrorMessage);
            }
        } else if (Array.isArray(item)) {
            // One push per element: spreading a large array would hit the engine's limit on
            // call arguments long before the node bound above.
            for (const child of item) {
                pending.push(child);
            }
        } else if (record(item)) {
            for (const [key, child] of Object.entries(item)) {
                pending.push(key, child);
            }
        }
    }
    assert(pending.length === 0, 'Every node was visited');
}

function postgresMetadata(value: unknown): string {
    const metadata = record(value) ? value : {};
    // JSON.stringify preserves lone surrogates as escapes that PostgreSQL JSONB rejects.
    postgresUnicode(metadata);
    return JSON.stringify(metadata);
}

const encoder = new TextEncoder();

export const byteLength = (value: unknown) => encoder.encode(JSON.stringify(value)).length;

function chunks<T>(rows: T[], size: number): T[][] {
    assert(Number.isInteger(size), 'Chunk size is an integer');
    assert(size > 0, 'Chunk size is positive');
    const count = Math.ceil(rows.length / size);
    const result = Array.from({ length: count }, (_, index) => {
        return rows.slice(index * size, (index + 1) * size);
    });
    assert(result.length === count, 'Every chunk is produced');
    return result;
}

function placeholders(count: number) {
    assert(count <= bindingsCountMax, 'Placeholders fit the binding limit');
    return Array(count).fill('?').join(',');
}

function identity(row: Row) {
    return JSON.stringify('id' in row ? [row.device_id, row.id] : [row.export_id]);
}

function queryInteger(url: URL, key: string, fallback: number, min: number, max: number) {
    assert(min <= fallback, 'The fallback is at least the minimum');
    assert(fallback <= max, 'The fallback is at most the maximum');
    const value = url.searchParams.get(key);
    const parsed = value === null ? fallback : parseInt(value, 10);
    if (!Number.isFinite(parsed)) {
        return fallback;
    }
    return Math.min(max, Math.max(min, parsed));
}

const rawHealthKitId = /^healthkit:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// The ordering subquery compares a stored record's export with the request's generation time.
function exportGeneratedBefore(table: string) {
    return ` AND (SELECT s.generated_at FROM sync_batches s WHERE s.workspace_id=${table}` +
        `.workspace_id AND s.export_id=${table}.export_id)<=?`;
}

function exportGeneratedBeforeV2(table: string) {
    return ` AND (SELECT s.generated_at FROM sync_batches s WHERE s.batch=${table}.batch)<=?`;
}

// Turns a v2 health row's stored values back into the API's text values in place.
function decodeHealth(rows: Row[], keepRaw: boolean): Row[] {
    for (const row of rows) {
        if ('id' in row) {
            row.id = decodeId(row.id);
        }
        for (const field of ['start_at', 'end_at']) {
            if (typeof row[field] === 'number') {
                row[field] = stamp(row[field]);
            }
        }
        if (!keepRaw) {
            delete row._row;
            delete row._dev;
        }
    }
    return rows;
}

// A v2 page or scan orders a timestamp's rows by row number, which every time index ends with,
// so a cursor seeks instead of sorting the tie; the public order is applied in the Worker.
const v2KeyColumns = 'r.start_at,r.dev _dev,r.rid id,r.row _row';
const v2DeviceJoin = ' CROSS JOIN devices d ON d.dev=r.dev';
const v2ListMetrics = 'd.device_id,r.rid id,t.value type,r.value,u.value unit,r.start_at,' +
    'r.end_at,o.name source_name,CASE WHEN o.has_bundle=1 THEN o.bundle_id END ' +
    "source_bundle_id,coalesce(r.metadata,'{}') metadata,s.export_id,s.timezone";
const v2ListWorkouts = 'd.device_id,r.rid id,t.value activity_type,r.start_at,r.end_at,' +
    'r.duration_seconds,r.total_energy_kcal,r.active_energy_kcal,r.distance_meters,' +
    'o.name source_name,CASE WHEN o.has_bundle=1 THEN o.bundle_id END source_bundle_id,' +
    "coalesce(r.metadata,'{}') metadata,s.export_id,s.timezone";
const v2SummaryMetrics = "r.type _type,r.unit _unit,r.value,CASE WHEN typeof(r.rid)='text' AND " +
    "substr(r.rid,1,20)='healthkit:aggregate:' THEN json_extract(coalesce(r.metadata,'{}')," +
    "'$.aggregation') IN ('daily_sum','daily_average') AND json_extract(coalesce(r.metadata," +
    "'{}'),'$.aggregation_period')='day' ELSE 0 END preferred";
const v2SummaryWorkouts = 'r.activity_type _activity,r.duration_seconds,r.distance_meters,' +
    'r.total_energy_kcal,r.active_energy_kcal';

function v2Words(table: Table) {
    return table === 'health_metrics'
        ? ' CROSS JOIN strings t ON t.sid=r.type CROSS JOIN strings u ON u.sid=r.unit'
        : ' CROSS JOIN strings t ON t.sid=r.activity_type';
}

// At a tie, a different delete export takes precedence over a same-export replacement.
function tombstoneSql(count: number) {
    return [
        `WITH ids(id) AS (VALUES ${Array(count).fill('(?)').join(',')})`,
        'INSERT INTO ingest_deletions',
        '(workspace_id,device_id,kind,id,permanent,generated_at,recreate_export_id)',
        'SELECT ?,?,?,id,?,?,? FROM ids WHERE 1',
        'ON CONFLICT(workspace_id,device_id,kind,id) DO UPDATE SET',
        'recreate_export_id=CASE WHEN ingest_deletions.generated_at<excluded.generated_at',
        'THEN excluded.recreate_export_id ELSE NULL END,',
        'generated_at=excluded.generated_at',
        'WHERE ingest_deletions.permanent=0 AND',
        '(ingest_deletions.generated_at<excluded.generated_at OR',
        '(ingest_deletions.generated_at=excluded.generated_at AND',
        'ingest_deletions.recreate_export_id<>excluded.recreate_export_id))',
    ].join('\n');
}

const summaryCache = new SummaryCache();

type UpsertOrder = { kind: string; generatedAt: string; recreate: boolean };
type Order = { stamp: string; keys: string[] };
type Filter = { sql: string; values: unknown[]; end: string | undefined };
type IngestScope = { workspace_id: string; device_id: string; export_id: string; at: string };
type IngestTable = readonly [kind: 'metric' | 'workout', table: Table, rows: Row[]];
type IngestPlan = {
    statements: D1PreparedStatement[];
    deletedIndexes: number[];
    duplicateIndexes: number[];
};
type Deletion = { id: string; kind: string };

function ingestDeletions(payload: Row): Deletion[] {
    if (payload.deletions !== undefined && !Array.isArray(payload.deletions)) {
        throw new HttpError(400, 'Expected deletions array');
    }
    // The request byte capacity bounds this array; its item count is checked by the caller.
    const deletions: Deletion[] = (payload.deletions ?? []).map((item: unknown, index: number) => {
        if (!record(item)) {
            throw new HttpError(400, `Expected deletions[${index}] object`);
        }
        const id = required(item.id, `deletions[${index}].id`);
        const kind = required(item.kind, `deletions[${index}].kind`);
        if (kind !== 'metric' && kind !== 'workout') {
            throw new HttpError(400, `Invalid deletions[${index}].kind`);
        }
        return { id, kind };
    });
    assert(Array.isArray(deletions), 'Deletions are an array');
    return deletions;
}

function ingestRecord(row: Row, kind: 'metric' | 'workout', table: Table, scope: IngestScope) {
    const field = kind + 's';
    const base = {
        workspace_id: scope.workspace_id,
        device_id: scope.device_id,
        id: required(row.id, `${field}.id`),
        start_at: timestamp(required(row.start_at, `${field}.start_at`)),
        end_at: timestamp(required(row.end_at, `${field}.end_at`)),
        source_name: required(row.source_name, `${field}.source_name`),
        source_bundle_id: typeof row.source_bundle_id === 'string' ? row.source_bundle_id : null,
        metadata: postgresMetadata(row.metadata),
        export_id: scope.export_id,
    };
    if (table === 'health_metrics') {
        return {
            ...base,
            type: required(row.type, 'metrics.type'),
            value: Number(row.value),
            unit: required(row.unit, 'metrics.unit'),
        };
    }
    assert(table === 'health_workouts', 'Records are metrics or workouts');
    return {
        ...base,
        activity_type: required(row.activity_type, 'workouts.activity_type'),
        duration_seconds: Number(row.duration_seconds),
        total_energy_kcal: nullableNumber(row.total_energy_kcal),
        active_energy_kcal: nullableNumber(row.active_energy_kcal),
        distance_meters: nullableNumber(row.distance_meters),
    };
}

function ingestSyncBatch(
    payload: Row,
    scope: IngestScope,
    generated_at: string,
    schema_version: number,
    counts: { metrics: number; workouts: number },
) {
    return {
        workspace_id: scope.workspace_id,
        export_id: scope.export_id,
        device_id: scope.device_id,
        generated_at,
        received_at: scope.at,
        schema_version,
        timezone: required(payload.timezone, 'timezone'),
        source: required(payload.source, 'source'),
        date_range_start: timestamp(required(payload.date_range?.start, 'date_range.start')),
        date_range_end: timestamp(required(payload.date_range?.end, 'date_range.end')),
        metrics_count: counts.metrics,
        workouts_count: counts.workouts,
    };
}

function storeOrder(table: Table): Order {
    if (table === 'sync_batches') {
        return { stamp: 'received_at', keys: ['export_id'] };
    }
    return { stamp: 'start_at', keys: ['device_id', 'id'] };
}

function storeJoin(table: Table) {
    if (table === 'sync_batches') {
        return '';
    }
    return ` JOIN sync_batches s ON s.workspace_id=r.workspace_id AND s.export_id=r.export_id`;
}

const summaryProjectionMetrics = "r.type,r.unit,r.value,CASE WHEN substr(r.id,1,20)=" +
    "'healthkit:aggregate:' THEN json_extract(r.metadata,'$.aggregation') IN " +
    "('daily_sum','daily_average') AND json_extract(r.metadata,'$.aggregation_period')='day' " +
    "ELSE 0 END preferred";
const summaryProjectionWorkouts =
    'r.activity_type,r.duration_seconds,r.distance_meters,r.total_energy_kcal,r.active_energy_kcal';

function storeStatsEmpty() {
    return {
        statements: 0,
        rowsRead: 0,
        rowsWritten: 0,
        maxBindings: 0,
        maxPageBytes: 0,
        summaryRows: 0,
        summaryGroups: 0,
        summaryKeyBytes: 0,
        summaryCacheHits: 0,
        summaryCacheMisses: 0,
        maxTieKeys: 0,
        maxTieBytes: 0,
        responseBytes: 0,
        durationMs: 0,
    };
}

export class Store {
    readonly collation = new SourceCollation();
    readonly dates = new LocalDates();
    readonly stats = storeStatsEmpty();
    firstSyncToday = false;
    private started = Date.now();
    private writable = false;
    private shard = '';
    // Schema 2 shards store health rows with integer keys (MEG-152); see src/v2.ts.
    private schema: 1 | 2 = 1;
    private readonly deviceNames = new Map<number, string>();
    private readonly wordNames = new Map<number, string>();

    // The shard is chosen per request with use(); a store without one cannot query.
    constructor(private db?: D1Database) { }

    get binding() {
        return this.shard;
    }

    use(db: D1Database, binding: string, writable: boolean, schema: 1 | 2 = 1) {
        assert(schema === 1 || schema === 2, 'A shard schema is 1 or 2');
        this.db = db;
        this.shard = binding;
        this.writable = writable;
        this.schema = schema;
    }

    get v2() {
        return this.schema === 2;
    }

    requireWritable() {
        if (!this.writable) {
            throw new HttpError(503, 'Workspace storage is temporarily read-only; retry later');
        }
    }

    statement(sql: string, values: unknown[] = []): D1PreparedStatement {
        // Callers chunk their values, so exceeding the D1 binding limit is a programmer error.
        assert(values.length <= bindingsCountMax, 'Binding capacity exceeded');
        for (const value of values) {
            postgresUnicode(value);
        }
        this.stats.maxBindings = Math.max(this.stats.maxBindings, values.length);
        return this.database().prepare(sql).bind(...values);
    }

    private database(): D1Database {
        assert(this.db !== undefined, 'A store queries only after its shard is chosen');
        return this.db;
    }

    async health() {
        await this.batch([this.statement('SELECT 1 FROM workspaces LIMIT 1')]);
    }

    async authenticate(hash: string, kind: Kind, workspaceId: string): Promise<Auth> {
        assert(hash.length > 0, 'A token hash is never empty');
        const rows = await this.batch([this.statement(
            'SELECT workspace_id FROM access_tokens WHERE token_hash=? AND kind=? AND ' +
            'workspace_id=? AND revoked_at IS NULL',
            [hash, kind, workspaceId],
        )]);
        if (!rows[0].results.length) {
            throw new HttpError(403, invalidTokenMessage);
        }
        const auth = { hash, kind, workspaceId };
        if (this.writable) {
            await this.mutate(auth, [this.statement(
                'UPDATE access_tokens SET last_used_at=? WHERE token_hash=?',
                [now(), hash],
            )]);
        }
        assert(auth.kind === kind, 'Authentication keeps the requested token kind');
        return auth;
    }

    async recheck(auth: Auth) {
        assert(auth.hash.length > 0, 'A token hash is never empty');
        const result = await this.batch([this.statement(
            'SELECT 1 FROM access_tokens WHERE token_hash=? AND kind=? AND workspace_id=? AND ' +
            'revoked_at IS NULL',
            [auth.hash, auth.kind, auth.workspaceId],
        )]);
        if (!result[0].results.length) {
            throw new HttpError(403, invalidTokenMessage);
        }
    }

    async createdAt(auth: Auth): Promise<string> {
        const [row] = await this.read(auth, 'SELECT created_at FROM workspaces WHERE id=?',
            [auth.workspaceId]);
        return row.created_at;
    }

    async provision(workspace: Row, tokens: Row[], oldAuth?: Auth) {
        assert(tokens.length > 0, 'A workspace is provisioned with tokens');
        const statements = [];
        if (oldAuth) {
            const workspaceId = oldAuth.workspaceId;
            statements.push(this.statement('DELETE FROM workspaces WHERE id=?', [workspaceId]));
        }
        statements.push(this.upsert('workspaces', workspace, ['id']));
        for (const token of tokens) {
            statements.push(this.upsert('access_tokens', token, ['id']));
        }
        if (oldAuth) {
            await this.mutate(oldAuth, statements);
        } else {
            await this.batch(statements);
        }
    }

    async rotate(auth: Auth, token: Row) {
        assert(token.workspace_id === auth.workspaceId, 'A rotated token stays in its workspace');
        assert(token.kind === 'agent_read', 'Only agent tokens rotate');
        await this.mutate(auth, [
            this.upsert('access_tokens', token, ['id']),
            this.statement(
                'UPDATE access_tokens SET revoked_at=? WHERE workspace_id=? AND ' +
                "kind='agent_read' AND revoked_at IS NULL AND id<>?",
                [token.created_at, auth.workspaceId, token.id],
            ),
        ]);
    }

    async ingest(auth: Auth, payload: Row, appVersion: string | null, windowStart?: string) {
        this.requireWritable();
        const scope: IngestScope = {
            workspace_id: auth.workspaceId,
            device_id: required(payload.device_id, 'device_id'),
            export_id: required(payload.export_id, 'export_id'),
            at: now(),
        };
        const allMetrics: Row[] = Array.isArray(payload.metrics) ? payload.metrics : [];
        const allWorkouts: Row[] = Array.isArray(payload.workouts) ? payload.workouts : [];
        const metrics = windowStart
            ? allMetrics.filter(row => withinIngestWindow(row, windowStart)) : allMetrics;
        const workouts = windowStart
            ? allWorkouts.filter(row => withinIngestWindow(row, windowStart)) : allWorkouts;
        const deletions = ingestDeletions(payload);
        const itemsCount = metrics.length + workouts.length + deletions.length;
        if (itemsCount > capacity.requestItems) {
            throw new HttpError(413, 'Too many records');
        }
        const plan: IngestPlan = {
            statements: [
                this.statement('SELECT last_seen_at FROM devices WHERE device_id=?',
                    [scope.device_id]),
                ...this.ingestDeviceStatements(scope, appVersion),
            ],
            deletedIndexes: [],
            duplicateIndexes: [],
        };
        if (itemsCount > 0) {
            this.ingestRecords(plan, payload, scope, { metrics, workouts, deletions });
        }
        const results = await this.mutate(auth, plan.statements);
        const previous = results[0].results[0]?.last_seen_at;
        this.firstSyncToday = !previous || previous < scope.at.slice(0, 10);
        let duplicates = 0;
        for (const index of plan.duplicateIndexes) {
            duplicates += Number(results[index].results[0].n);
        }
        let deleted = 0;
        for (const index of plan.deletedIndexes) {
            deleted += results[index].results.length;
        }
        return {
            ok: true,
            received: metrics.length + workouts.length,
            duplicates,
            deleted,
            workspace_id: scope.workspace_id,
            export_id: scope.export_id,
            ...(windowStart ? {
                skipped_outside_window: allMetrics.length + allWorkouts.length
                    - metrics.length - workouts.length,
            } : {}),
        };
    }

    async list(table: Table, auth: Auth, url: URL) {
        const limit = queryInteger(url, 'limit', listLimitDefault, listLimitMin, listLimitMax);
        const offset = queryInteger(url, 'offset', 0, 0, listOffsetMax);
        const keys = await this.selectKeys(table, auth, url, limit, offset);
        const pageKeys = keys.slice(0, limit);
        const byKey = await this.listRows(table, auth, url, pageKeys);
        const order = storeOrder(table);
        for (const key of pageKeys) {
            if (byKey.get(identity(key))?.[order.stamp] !== key[order.stamp]) {
                throw new HttpError(503, paginationChangedMessage);
            }
        }
        // Selecting the keys again proves that no row moved into or out of the page meanwhile.
        const confirmation = await this.selectKeys(table, auth, url, limit, offset);
        if (JSON.stringify(keys) !== JSON.stringify(confirmation)) {
            throw new HttpError(503, paginationChangedMessage);
        }
        const items = pageKeys.map(key => this.toAgent(byKey.get(identity(key))!, table));
        assert(items.length <= limit, 'A page holds at most its limit');
        return { items, page: { limit, offset, has_more: keys.length > limit } };
    }

    async catalog(auth: Auth) {
        const metric_types = await this.catalogValues(auth, 'health_metrics', 'type');
        const activity_types = await this.catalogValues(auth, 'health_workouts', 'activity_type');
        const timezones = await this.catalogValues(auth, 'sync_batches', 'timezone');
        const devices = await this.read(
            auth,
            'SELECT device_id,label FROM workspace_devices WHERE workspace_id=? LIMIT ?',
            [auth.workspaceId, capacity.devices + 1],
        );
        if (devices.length > capacity.devices) {
            throw new HttpError(503, 'Device catalog capacity exceeded');
        }
        devices.sort((left, right) => this.collation.compare(left.device_id, right.device_id));
        return { metric_types, activity_types, timezones, devices };
    }

    async summaries(auth: Auth, url: URL) {
        const filters = [
            this.filter('health_metrics', auth, url),
            this.filter('health_workouts', auth, url),
        ];
        const revision = this.writable ? await this.summaryRevision(auth, true) : null;
        // The database-generated revision separates databases and invalidates every
        // isolate's cache, including writes from old Worker versions and admin SQL.
        const key = JSON.stringify([this.shard, auth.workspaceId, revision, filters]);
        const cached = revision ? summaryCache.get(key) : undefined;
        if (cached) {
            return this.summariesCached(cached);
        }
        this.stats.summaryCacheMisses++;
        const result = await this.scanSummaries(auth, url);
        // Cache only a result whose revision did not change while it was computed.
        if (revision && revision === await this.summaryRevision(auth)) {
            const body = JSON.stringify(result);
            summaryCache.put(key, body, this.stats.summaryGroups, this.stats.summaryKeyBytes);
        }
        return result;
    }

    finish(responseBytes: number) {
        assert(responseBytes >= 0, 'A response has a byte count');
        this.stats.responseBytes = responseBytes;
        this.stats.durationMs = Date.now() - this.started;
        return this.stats;
    }

    private async batch(statements: D1PreparedStatement[]): Promise<D1Result<Row>[]> {
        assert(statements.length > 0, 'A batch has statements');
        this.stats.statements += statements.length;
        if (this.stats.statements > capacity.statements) {
            throw new HttpError(503, 'Request query capacity exceeded');
        }
        const results = await this.database().batch<Row>(statements);
        for (const result of results) {
            this.stats.rowsRead += result.meta.rows_read ?? 0;
            this.stats.rowsWritten += result.meta.rows_written ?? 0;
        }
        return results;
    }

    private guard(auth: Auth) {
        // A failed SQL expression aborts the entire D1 batch, including earlier writes.
        return this.statement(
            'SELECT CASE WHEN EXISTS(SELECT 1 FROM access_tokens WHERE token_hash=? AND kind=? ' +
            'AND workspace_id=? AND revoked_at IS NULL) THEN 1 ELSE ' +
            "json('invalid authorization') END AS authorized",
            [auth.hash, auth.kind, auth.workspaceId],
        );
    }

    // Runs statements behind the authorization guard, and returns only their own results.
    private async mutate(auth: Auth, statements: D1PreparedStatement[]) {
        assert(statements.length > 0, 'A mutation has statements');
        let results: D1Result<Row>[];
        try {
            results = await this.batch([this.guard(auth), ...statements]);
        } catch (error) {
            // A revoked token explains the failure as a 403 before any database error does.
            await this.recheck(auth);
            if (error instanceof Error) {
                if (/SQLITE_FULL|database or disk is full/i.test(error.message)) {
                    throw new HttpError(503, 'Hosted storage shard is full; retry later');
                }
                if (error.message.includes('export generation is immutable')) {
                    throw new HttpError(409, 'Export ID already has a different generated_at');
                }
            }
            throw error;
        }
        return results.slice(1);
    }

    private async read(auth: Auth, sql: string, values: unknown[] = []): Promise<Row[]> {
        const result = await this.mutate(auth, [this.statement(sql, values)]);
        const rows = result[0].results;
        const bytes = byteLength(rows);
        this.stats.maxPageBytes = Math.max(this.stats.maxPageBytes, bytes);
        if (bytes > capacity.responseBytes) {
            throw new HttpError(503, resultCapacityMessage);
        }
        return rows;
    }

    private upsert(table: string, row: Row, keys: string[], order?: UpsertOrder) {
        assert(keys.length > 0, 'An upsert has a conflict key');
        const columns = Object.keys(row);
        const updates = columns.filter(column => !keys.includes(column));
        assert(updates.length > 0, 'An upsert updates at least one column');
        const tombstone = 'SELECT 1 FROM ingest_deletions WHERE workspace_id=? AND ' +
            'device_id=? AND kind=? AND id=?';
        let input = `VALUES (${placeholders(columns.length)})`;
        let update = '';
        let orderValues: unknown[] = [];
        if (order) {
            const key = [row.workspace_id, row.device_id, order.kind, row.id];
            input = `SELECT ${placeholders(columns.length)} WHERE NOT EXISTS (${tombstone} AND ` +
                '(permanent=1 OR generated_at>? OR ' +
                '(generated_at=? AND recreate_export_id IS NOT ?)))';
            update = ` WHERE NOT EXISTS (${tombstone}) OR ` +
                '(SELECT s.generated_at FROM sync_batches s ' +
                `WHERE s.workspace_id=${table}.workspace_id AND s.export_id=${table}.export_id)<=?`;
            const recreateExportId = order.recreate ? row.export_id : '';
            orderValues = [
                ...key, order.generatedAt, order.generatedAt, recreateExportId,
                ...key, order.generatedAt,
            ];
        }
        const assignments = updates.map(column => `${column}=excluded.${column}`).join(',');
        const sql = `INSERT INTO ${table} (${columns.join(',')}) ${input} ` +
            `ON CONFLICT (${keys.join(',')}) DO UPDATE SET ${assignments}${update}`;
        return this.statement(sql, [...Object.values(row), ...orderValues]);
    }

    private ingestDeviceStatements(scope: IngestScope, appVersion: string | null) {
        const { workspace_id, device_id, at } = scope;
        return [
            this.statement(
                'INSERT INTO devices(device_id,first_seen_at,last_seen_at,app_version) ' +
                'VALUES(?,?,?,?) ON CONFLICT(device_id) DO UPDATE SET ' +
                'last_seen_at=excluded.last_seen_at,app_version=excluded.app_version',
                [device_id, at, at, appVersion],
            ),
            this.statement(
                'INSERT INTO workspace_devices(workspace_id,device_id,created_at,last_seen_at) ' +
                'VALUES(?,?,?,?) ON CONFLICT(workspace_id,device_id) DO UPDATE SET ' +
                'created_at=excluded.created_at,last_seen_at=excluded.last_seen_at',
                [workspace_id, device_id, at, at],
            ),
        ];
    }

    // Statement order matters: deletes, tombstones, duplicate counts, the sync batch, then the
    // records, so that the batch's records are checked against the tombstones it writes.
    private ingestRecords(
        plan: IngestPlan,
        payload: Row,
        scope: IngestScope,
        input: { metrics: Row[]; workouts: Row[]; deletions: Deletion[] },
    ) {
        const schema_version = Number(payload.schema_version ?? 1);
        const generated_at = timestamp(required(payload.generated_at, 'generated_at'));
        if (!Number.isInteger(schema_version)) {
            throw new HttpError(500, internalErrorMessage);
        }
        if (schema_version < schemaVersionMin || schema_version > schemaVersionMax) {
            throw new HttpError(500, internalErrorMessage);
        }
        const tables: IngestTable[] = [
            ['metric', 'health_metrics', input.metrics],
            ['workout', 'health_workouts', input.workouts],
        ];
        this.ingestDeletionStatements(plan, scope, generated_at, tables, input.deletions);
        for (const [, table, rows] of tables) {
            this.ingestDuplicateStatements(plan, scope, table, rows);
        }
        const counts = { metrics: input.metrics.length, workouts: input.workouts.length };
        const batch = ingestSyncBatch(payload, scope, generated_at, schema_version, counts);
        plan.statements.push(this.upsert('sync_batches', batch, ['workspace_id', 'export_id']));
        const deleted = new Set(input.deletions.map(d => JSON.stringify([d.kind, d.id])));
        const records: D1PreparedStatement[] = [];
        const names: Row[] = [];
        for (const [kind, table, rows] of tables) {
            for (const original of chunks(rows, sourceChunkRows)) {
                if (new Set(original.map(row => row.id)).size !== original.length) {
                    throw new HttpError(500, internalErrorMessage);
                }
                for (const row of original) {
                    const values = ingestRecord(row, kind, table, scope);
                    const recreate = deleted.has(JSON.stringify([kind, values.id]));
                    const order = { kind, generatedAt: generated_at, recreate };
                    const keys = ['workspace_id', 'device_id', 'id'];
                    if (this.v2) {
                        names.push(values);
                        records.push(this.upsertV2(table, values, order));
                    } else {
                        records.push(this.upsert(table, values, keys, order));
                    }
                }
            }
        }
        // A v2 record looks up its names, so the names are inserted before the records.
        plan.statements.push(...this.nameStatements(names), ...records);
    }

    // Adds the records' type, unit, activity and source names to a v2 shard's lookup tables.
    private nameStatements(rows: Row[]): D1PreparedStatement[] {
        const words = new Set<string>();
        const sources = new Map<string, unknown[]>();
        for (const row of rows) {
            for (const field of ['type', 'unit', 'activity_type']) {
                if (typeof row[field] === 'string') {
                    words.add(row[field]);
                }
            }
            const source = sourceValues(row.source_name, row.source_bundle_id);
            sources.set(JSON.stringify(source), source);
        }
        const statements = chunks([...words], bindingsCountMax).map(part => this.statement(
            `INSERT OR IGNORE INTO strings(value) VALUES ${part.map(() => '(?)').join(',')}`,
            part,
        ));
        const perStatement = Math.floor(bindingsCountMax / 3);
        for (const part of chunks([...sources.values()], perStatement)) {
            statements.push(this.statement(
                'INSERT OR IGNORE INTO sources(name,has_bundle,bundle_id) VALUES ' +
                part.map(() => '(?,?,?)').join(','),
                part.flat(),
            ));
        }
        return statements;
    }

    // The v2 form of a record upsert: the same tombstone and ordering rules, on integer keys.
    private upsertV2(table: Table, row: Row, order: UpsertOrder) {
        checkText(row);
        const tombstone = 'SELECT 1 FROM ingest_deletions WHERE workspace_id=? AND ' +
            'device_id=? AND kind=? AND id=?';
        const key = [row.workspace_id, row.device_id, order.kind, row.id];
        const recreateExportId = order.recreate ? row.export_id : '';
        const metric = table === 'health_metrics';
        const updates = metric
            ? ['type', 'value', 'unit', 'start_at', 'end_at', 'src', 'metadata', 'batch']
            : ['activity_type', 'start_at', 'end_at', 'duration_seconds', 'total_energy_kcal',
                'active_energy_kcal', 'distance_meters', 'src', 'metadata', 'batch'];
        const head = `${v2Sql.wk},${v2Sql.dev},?`;
        const tail = `?,?,${v2Sql.source},?,${v2Sql.batch}`;
        const select = metric ? `${head},${v2Sql.word},?,${v2Sql.word},${tail}`
            : `${head},${v2Sql.word},?,?,?,?,?,?,${v2Sql.source},?,${v2Sql.batch}`;
        const body = metric ? [row.type, row.value, row.unit, micros(row.start_at),
            micros(row.end_at)] : [row.activity_type, micros(row.start_at), micros(row.end_at),
            row.duration_seconds, row.total_energy_kcal, row.active_energy_kcal,
            row.distance_meters];
        const values = [row.workspace_id, row.device_id, encodeId(row.id), ...body,
            ...sourceValues(row.source_name, row.source_bundle_id), encodeMetadata(row.metadata),
            row.workspace_id, row.export_id, ...key, order.generatedAt, order.generatedAt,
            recreateExportId, ...key, order.generatedAt];
        const sql = `INSERT INTO ${table} (wk,dev,rid,${updates.join(',')}) SELECT ${select} ` +
            `WHERE NOT EXISTS (${tombstone} AND (permanent=1 OR generated_at>? OR ` +
            '(generated_at=? AND recreate_export_id IS NOT ?))) ON CONFLICT (wk,dev,rid) DO ' +
            `UPDATE SET ${updates.map(column => `${column}=excluded.${column}`).join(',')} ` +
            `WHERE NOT EXISTS (${tombstone}) OR (SELECT s.generated_at FROM sync_batches s ` +
            `WHERE s.batch=${table}.batch)<=?`;
        return this.statement(sql, values);
    }

    private ingestDeletionStatements(
        plan: IngestPlan,
        scope: IngestScope,
        generated_at: string,
        tables: IngestTable[],
        deletions: Deletion[],
    ) {
        const { workspace_id, device_id, export_id } = scope;
        const tombstones: D1PreparedStatement[] = [];
        for (const [kind, table] of tables) {
            const ids = [...new Set<string>(deletions.filter(d => d.kind === kind).map(d => d.id))];
            // UUIDs are never reused by HealthKit. Only reusable IDs consult the client clock.
            for (const permanent of [true, false]) {
                const matching = ids.filter(id => rawHealthKitId.test(id) === permanent);
                for (const part of chunks(matching, deletionIdsPerStatementMax)) {
                    plan.deletedIndexes.push(plan.statements.length);
                    plan.statements.push(this.deleteStatement(
                        table, workspace_id, device_id, part, permanent ? null : generated_at,
                    ));
                    const recreateExportId = permanent ? null : export_id;
                    tombstones.push(this.statement(tombstoneSql(part.length), [
                        ...part, workspace_id, device_id, kind, Number(permanent), generated_at,
                        recreateExportId,
                    ]));
                }
            }
        }
        assert(tombstones.length === plan.deletedIndexes.length, 'Each delete has a tombstone');
        plan.statements.push(...tombstones);
    }

    private deleteStatement(
        table: Table,
        workspaceId: string,
        deviceId: string,
        ids: string[],
        generatedAt: string | null,
    ) {
        const generated = generatedAt === null ? [] : [generatedAt];
        if (this.v2) {
            const order = generatedAt === null ? '' : exportGeneratedBeforeV2(table);
            return this.statement(
                `DELETE FROM ${table} WHERE wk=${v2Sql.wk} AND dev=${v2Sql.dev} AND rid IN ` +
                `(${placeholders(ids.length)})${order} RETURNING rid`,
                [workspaceId, deviceId, ...ids.map(encodeId), ...generated],
            );
        }
        const order = generatedAt === null ? '' : exportGeneratedBefore(table);
        return this.statement(
            `DELETE FROM ${table} WHERE workspace_id=? AND device_id=? AND id IN ` +
            `(${placeholders(ids.length)})${order} RETURNING id`,
            [workspaceId, deviceId, ...ids, ...generated],
        );
    }

    private ingestDuplicateStatements(
        plan: IngestPlan,
        scope: IngestScope,
        table: Table,
        rows: Row[],
    ) {
        const ids = rows.map(row => String(row.id)).filter(Boolean);
        // The source counts distinct IDs separately in each original 100-item chunk.
        for (const original of chunks(ids, sourceChunkRows)) {
            for (const part of chunks([...new Set(original)], duplicateIdsPerStatementMax)) {
                plan.duplicateIndexes.push(plan.statements.length);
                const keys = this.v2 ? `wk=${v2Sql.wk} AND dev=${v2Sql.dev} AND rid`
                    : 'workspace_id=? AND device_id=? AND id';
                plan.statements.push(this.statement(
                    `SELECT count(*) AS n FROM ${table} WHERE ${keys} IN ` +
                    `(${placeholders(part.length)})`,
                    [scope.workspace_id, scope.device_id,
                        ...(this.v2 ? part.map(encodeId) : part)],
                ));
            }
        }
    }

    private healthV2(table: Table) {
        return this.v2 && table !== 'sync_batches';
    }

    private filter(table: Table, auth: Auth, url: URL, summaryCandidates = false): Filter {
        const v2 = this.healthV2(table);
        const clauses = [v2 ? `r.wk=${v2Sql.wk}` : 'r.workspace_id=?'];
        const values: unknown[] = [auth.workspaceId];
        let end: string | undefined;
        let field = 'device_id';
        if (table === 'health_metrics') {
            field = 'type';
        } else if (table === 'health_workouts') {
            field = 'activity_type';
        }
        if (url.searchParams.has(field)) {
            clauses.push(v2 ? `r.${field}=${v2Sql.word}` : `r.${field}=?`);
            values.push(url.searchParams.get(field));
        }
        const bounds = [
            ['from', table === 'sync_batches' ? 'date_range_end' : 'start_at', '>='],
            ['to', table === 'sync_batches' ? 'date_range_start' : 'end_at', '<='],
        ];
        for (const [parameter, column, operator] of bounds) {
            const value = url.searchParams.get(parameter);
            if (value) {
                const dateOnly = /^\d{4}-\d{2}-\d{2}$/.test(value);
                const bound = timestamp(dateOnly ? value + 'T00:00:00Z' : value);
                // Summary candidates are bounded by start_at in SQL, and the caller rejects
                // candidates that end too late, so that the scan stays bounded by the index.
                const candidateEnd = summaryCandidates && parameter === 'to';
                if (candidateEnd) {
                    end = bound;
                }
                clauses.push(`r.${candidateEnd ? 'start_at' : column}${operator}?`);
                values.push(v2 ? micros(bound) : bound);
            }
        }
        assert(clauses.length === values.length, 'Every clause binds one value');
        assert(values.length <= 4, 'A filter binds at most four values');
        return { sql: clauses.join(' AND '), values, end };
    }

    // Selects the keys of rows [offset, offset + limit] in public order. SQL orders by binary
    // collation; rows that share a timestamp are reordered with the source collation. The window's
    // interior timestamps are complete in the window; its boundary timestamps may continue
    // outside it, so their whole tie is read and sorted.
    private async selectKeys(table: Table, auth: Auth, url: URL, limit: number, offset: number) {
        assert(limit >= listLimitMin, 'The limit is clamped');
        assert(offset >= 0, 'The offset is clamped');
        const filter = this.filter(table, auth, url);
        const order = storeOrder(table);
        const columns = [order.stamp, ...order.keys].map(column => 'r.' + column).join(',');
        const binaryKeys = order.keys.map(key => 'r.' + key + ' COLLATE BINARY').join(',');
        const window = this.healthV2(table) ? await this.nameDevices(auth, await this.read(
            auth,
            `SELECT ${v2KeyColumns} FROM ${table} r WHERE ${filter.sql} ` +
            'ORDER BY r.start_at DESC,r.row LIMIT ? OFFSET ?',
            [...filter.values, limit + 1, offset],
        )) : await this.read(
            auth,
            `SELECT ${columns} FROM ${table} r WHERE ${filter.sql} ` +
            `ORDER BY r.${order.stamp} DESC,${binaryKeys} LIMIT ? OFFSET ?`,
            [...filter.values, limit + 1, offset],
        );
        if (!window.length) {
            return [];
        }
        const stamps = [...new Set<string>(window.map(row => row[order.stamp]))];
        const selected: Row[] = [];
        for (let index = 0; index < stamps.length; index++) {
            const stamp = stamps[index];
            const boundary = index === 0 || index === stamps.length - 1;
            if (boundary) {
                const tie = await this.selectTie(table, auth, filter, stamp);
                const start = Math.max(0, offset - tie.before);
                const end = Math.min(tie.group.length, offset + limit + 1 - tie.before);
                selected.push(...tie.group.slice(start, end));
            } else {
                const group = window.filter(row => row[order.stamp] === stamp);
                selected.push(...group.sort(this.collation.key));
            }
        }
        return selected;
    }

    // Reads every row that shares `stamp`, in pages, and sorts them with the source collation.
    private async selectTie(table: Table, auth: Auth, filter: Filter, stamp: string) {
        const order = storeOrder(table);
        const columns = [order.stamp, ...order.keys].map(column => 'r.' + column).join(',');
        const stampValue = this.healthV2(table) ? micros(stamp) : stamp;
        const [counts] = await this.read(
            auth,
            `SELECT (SELECT count(*) FROM ${table} r WHERE ${filter.sql} AND ` +
            `r.${order.stamp}>?) before_count,(SELECT count(*) FROM ${table} r WHERE ` +
            `${filter.sql} AND r.${order.stamp}=?) tie_count`,
            [...filter.values, stampValue, ...filter.values, stampValue],
        );
        const before = Number(counts.before_count);
        const count = Number(counts.tie_count);
        if (count > capacity.tieKeys) {
            throw new HttpError(503, orderingCapacityMessage);
        }
        const group: Row[] = [];
        let bytes = 0;
        let cursor: Row | undefined;
        let complete = false;
        // Each full page adds pageRows keys, and more than tieKeys keys fail, so the pages end.
        const pagesMax = Math.floor(capacity.tieKeys / capacity.pageRows) + 2;
        for (let pageIndex = 0; pageIndex < pagesMax; pageIndex++) {
            const page = await this.selectTiePage(table, auth, filter, stamp, cursor);
            bytes += byteLength(page);
            if (bytes > capacity.tieBytes) {
                throw new HttpError(503, orderingCapacityMessage);
            }
            if (group.length + page.length > capacity.tieKeys) {
                throw new HttpError(503, orderingCapacityMessage);
            }
            group.push(...page);
            if (page.length < capacity.pageRows) {
                complete = true;
                break;
            }
            cursor = page[page.length - 1];
        }
        assert(complete, 'Tie pages end before their bound');
        if (group.length !== count) {
            throw new HttpError(503, paginationChangedMessage);
        }
        this.stats.maxTieKeys = Math.max(this.stats.maxTieKeys, group.length);
        this.stats.maxTieBytes = Math.max(this.stats.maxTieBytes, bytes);
        group.sort(this.collation.key);
        return { before, group };
    }

    private selectTiePage(
        table: Table,
        auth: Auth,
        filter: Filter,
        stamp: string,
        cursor: Row | undefined,
    ) {
        if (this.healthV2(table)) {
            return this.selectTiePageV2(table, auth, filter, stamp, cursor);
        }
        const order = storeOrder(table);
        const columns = [order.stamp, ...order.keys].map(column => 'r.' + column).join(',');
        const binaryKeys = order.keys.map(key => 'r.' + key + ' COLLATE BINARY').join(',');
        let cursorSql = '';
        let cursorValues: unknown[] = [];
        if (cursor) {
            if (order.keys.length === 1) {
                cursorSql = ' AND r.export_id COLLATE BINARY>?';
                cursorValues = [cursor.export_id];
            } else {
                cursorSql = ' AND (r.device_id,r.id)>(?,?)';
                cursorValues = [cursor.device_id, cursor.id];
            }
        }
        return this.read(
            auth,
            `SELECT ${columns} FROM ${table} r WHERE ${filter.sql} AND r.${order.stamp}=?` +
            `${cursorSql} ORDER BY ${binaryKeys} LIMIT ?`,
            [...filter.values, stamp, ...cursorValues, capacity.pageRows],
        );
    }

    private async selectTiePageV2(
        table: Table,
        auth: Auth,
        filter: Filter,
        stamp: string,
        cursor: Row | undefined,
    ) {
        const cursorSql = cursor ? ' AND r.row>?' : '';
        const cursorValues = cursor ? [cursor._row] : [];
        return this.nameDevices(auth, await this.read(
            auth,
            `SELECT ${v2KeyColumns} FROM ${table} r WHERE ${filter.sql} AND ` +
            `r.start_at=?${cursorSql} ORDER BY r.row LIMIT ?`,
            [...filter.values, micros(stamp), ...cursorValues, capacity.pageRows],
        ));
    }

    // Names a v2 summary row's type, unit or activity from a per-request map.
    private async nameWords(auth: Auth, rows: Row[]) {
        const fields = [['_type', 'type'], ['_unit', 'unit'], ['_activity', 'activity_type']];
        const unknown = new Set<number>();
        for (const row of rows) {
            for (const [raw] of fields) {
                if (raw in row && !this.wordNames.has(row[raw])) {
                    unknown.add(row[raw]);
                }
            }
        }
        for (const part of chunks([...unknown], bindingsCountMax)) {
            const found = await this.read(auth,
                `SELECT sid,value FROM strings WHERE sid IN (${placeholders(part.length)})`, part);
            for (const row of found) {
                this.wordNames.set(row.sid, row.value);
            }
        }
        for (const row of rows) {
            for (const [raw, field] of fields) {
                if (raw in row) {
                    const name = this.wordNames.get(row[raw]);
                    if (name === undefined) {
                        throw new HttpError(500, internalErrorMessage);
                    }
                    row[field] = name;
                    delete row[raw];
                }
            }
        }
        return rows;
    }

    // Decodes v2 key rows and names their devices from a per-request map, so that a long scan
    // reads each device once instead of joining it on every row.
    private async nameDevices(auth: Auth, rows: Row[]) {
        decodeHealth(rows, true);
        const unknown = [...new Set<number>(rows.map(row => row._dev))]
            .filter(dev => !this.deviceNames.has(dev));
        for (const part of chunks(unknown, bindingsCountMax)) {
            const found = await this.read(auth,
                `SELECT dev,device_id FROM devices WHERE dev IN (${placeholders(part.length)})`,
                part);
            for (const row of found) {
                this.deviceNames.set(row.dev, row.device_id);
            }
        }
        for (const row of rows) {
            const name = this.deviceNames.get(row._dev);
            if (name === undefined) {
                throw new HttpError(500, internalErrorMessage);
            }
            row.device_id = name;
        }
        return rows;
    }

    // Reads the full rows for the selected keys, keyed by identity.
    private async listRows(table: Table, auth: Auth, url: URL, pageKeys: Row[]) {
        const filter = this.filter(table, auth, url);
        const order = storeOrder(table);
        const v2 = this.healthV2(table);
        const keyCount = v2 ? 1 : order.keys.length;
        const chunkSize = Math.floor((bindingsCountMax - filter.values.length) / keyCount);
        assert(chunkSize > 0, 'Every key chunk binds at least one key');
        const items: Row[] = [];
        const timezone = table === 'sync_batches' ? '' : ',s.timezone';
        const predicates = order.keys.map(key => `r.${key}=selected.${key}`).join(' AND ');
        for (const part of chunks(pageKeys, chunkSize)) {
            if (v2) {
                const projection = table === 'health_metrics' ? v2ListMetrics : v2ListWorkouts;
                items.push(...decodeHealth(await this.read(
                    auth,
                    `WITH selected(row) AS (VALUES ${part.map(() => '(?)').join(',')}) ` +
                    `SELECT ${projection} FROM selected CROSS JOIN ${table} r${v2DeviceJoin}` +
                    `${v2Words(table)} ` +
                    'CROSS JOIN sources o ON o.src=r.src CROSS JOIN sync_batches s ' +
                    `ON s.batch=r.batch WHERE ${filter.sql} AND r.row=selected.row`,
                    [...part.map(key => key._row), ...filter.values],
                ), false));
                continue;
            }
            const selected = part.map(() => `(${placeholders(order.keys.length)})`).join(',');
            const keyValues = part.flatMap(key => order.keys.map(name => key[name]));
            const rows = await this.read(
                auth,
                `WITH selected(${order.keys.join(',')}) AS (VALUES ${selected}) ` +
                `SELECT r.*${timezone} FROM selected CROSS JOIN ${table} r${storeJoin(table)} ` +
                `WHERE ${filter.sql} AND ${predicates}`,
                [...keyValues, ...filter.values],
            );
            items.push(...rows);
        }
        return new Map(items.map(row => [identity(row), row]));
    }

    private toAgent(row: Row, table: Table): Row {
        const result = { ...row };
        delete result.workspace_id;
        if (this.v2 && table === 'sync_batches') {
            delete result.batch;
        }
        const timestampFields = [
            'start_at', 'end_at', 'generated_at', 'received_at',
            'date_range_start', 'date_range_end',
        ];
        for (const field of timestampFields) {
            if (result[field]) {
                result[field] = wireTimestamp(result[field]);
            }
        }
        if (table !== 'sync_batches') {
            result.metadata = JSON.parse(result.metadata ?? '{}');
            result.local_date = this.dates.get(row.start_at, row.timezone);
        }
        assert(!('workspace_id' in result), 'Agent rows never expose the workspace');
        return result;
    }

    // Distinct values in default (UTF-16 code unit) order, as the source returned them.
    private async catalogValues(auth: Auth, table: string, column: string) {
        const v2 = this.v2 && table !== 'sync_batches';
        const rows = await this.read(
            auth,
            v2 ? `SELECT t.value value FROM ${table} r CROSS JOIN strings t ON t.sid=r.${column} ` +
                `WHERE r.wk=${v2Sql.wk} LIMIT ${catalogValuesMax}`
                : `SELECT ${column} value FROM ${table} WHERE workspace_id=? ` +
                `LIMIT ${catalogValuesMax}`,
            [auth.workspaceId],
        );
        const values = [...new Set<string>(rows.map(row => String(row.value)).filter(Boolean))];
        assert(values.length <= catalogValuesMax, 'Catalog values are bounded by the query');
        return values.sort();
    }

    private async summaryRevision(auth: Auth, observe = false): Promise<string | null> {
        const statements: D1PreparedStatement[] = [];
        if (observe) {
            statements.push(this.statement(
                'UPDATE workspace_summary_revisions SET dirty=0 WHERE workspace_id=? AND dirty=1',
                [auth.workspaceId],
            ));
        }
        statements.push(this.statement(
            'SELECT revision FROM workspace_summary_revisions WHERE workspace_id=?',
            [auth.workspaceId],
        ));
        try {
            const results = await this.mutate(auth, statements);
            return results.at(-1)!.results[0]?.revision ?? null;
        } catch (error) {
            // A database that predates summary revisions simply has no cacheable revision.
            const message = error instanceof Error ? error.message : '';
            if (message.includes('no such table: workspace_summary_revisions')) {
                return null;
            }
            throw error;
        }
    }

    private summariesCached(cached: { body: string; groups: number; keyBytes: number }) {
        // A cached result still has to fit this request's capacity.
        if (cached.groups > capacity.groups) {
            throw new HttpError(503, summaryCapacityMessage);
        }
        if (cached.keyBytes > capacity.groupBytes) {
            throw new HttpError(503, summaryCapacityMessage);
        }
        this.stats.summaryGroups = cached.groups;
        this.stats.summaryKeyBytes = cached.keyBytes;
        this.stats.summaryCacheHits++;
        return JSON.parse(cached.body) as ReturnType<Summaries['finish']>;
    }

    private async scanSummaries(auth: Auth, url: URL) {
        const summary = new Summaries(
            this.dates,
            capacity.groups,
            capacity.groupBytes,
            this.collation,
        );
        for (const table of ['health_metrics', 'health_workouts'] as const) {
            await this.scanSummaryTable(summary, table, auth, url);
        }
        this.stats.summaryGroups = summary.groupCount;
        this.stats.summaryKeyBytes = summary.groupKeyBytes;
        assert(this.stats.summaryRows <= capacity.summaryRows, 'The scan stays within capacity');
        return summary.finish();
    }

    private async scanSummaryTable(
        summary: Summaries,
        table: 'health_metrics' | 'health_workouts',
        auth: Auth,
        url: URL,
    ) {
        const filter = this.filter(table, auth, url, true);
        let cursor: Row | undefined;
        let complete = false;
        // Every full page reads at least one row toward summaryRows, which fails when exceeded.
        const pagesMax = Math.ceil(capacity.summaryRows / capacity.pageRows) + 2;
        for (let pageIndex = 0; pageIndex < pagesMax; pageIndex++) {
            const remaining = capacity.summaryRows - this.stats.summaryRows;
            const limit = Math.min(capacity.pageRows, remaining + 1);
            assert(limit > 0, 'A summary page reads at least one row');
            const rows = await this.scanSummaryRows(table, auth, filter, cursor, limit);
            this.stats.summaryRows += rows.length;
            if (this.stats.summaryRows > capacity.summaryRows) {
                throw new HttpError(503, summaryScanCapacityMessage);
            }
            for (const row of rows) {
                // Count candidates rejected by end_at: pushing this predicate into SQL could hide
                // an unbounded scan.
                if (filter.end && row.end_at > filter.end) {
                    continue;
                }
                if (table === 'health_metrics') {
                    summary.metric(row);
                } else {
                    summary.workout(row);
                }
            }
            if (rows.length < limit) {
                complete = true;
                break;
            }
            cursor = rows[rows.length - 1];
        }
        assert(complete, 'Summary pages end before their bound');
    }

    // Seeks in the boundary tie and the older range separately; never rescans a tie's prefix.
    private async scanSummaryRows(
        table: 'health_metrics' | 'health_workouts',
        auth: Auth,
        filter: Filter,
        cursor: Row | undefined,
        limit: number,
    ) {
        const rows: Row[] = [];
        const v2 = this.v2;
        if (cursor) {
            const tieValues = v2 ? [micros(cursor.start_at), cursor._row]
                : [cursor.start_at, cursor.device_id, cursor.id];
            const tiePredicate = v2 ? ' AND r.start_at=? AND r.row>?'
                : ' AND r.start_at=? AND (r.device_id,r.id)>(?,?)';
            rows.push(...await this.scanSummaryPage(
                table, auth, filter, tiePredicate, tieValues, limit,
            ));
        }
        if (rows.length < limit) {
            const olderPredicate = cursor ? ' AND r.start_at<?' : '';
            const olderValues = cursor ? [v2 ? micros(cursor.start_at) : cursor.start_at] : [];
            const olderLimit = limit - rows.length;
            rows.push(...await this.scanSummaryPage(
                table, auth, filter, olderPredicate, olderValues, olderLimit,
            ));
        }
        return rows;
    }

    private async scanSummaryPage(
        table: 'health_metrics' | 'health_workouts',
        auth: Auth,
        filter: Filter,
        predicate: string,
        values: unknown[],
        limit: number,
    ) {
        assert(limit > 0, 'A summary page reads at least one row');
        if (this.v2) {
            const projection =
                table === 'health_metrics' ? v2SummaryMetrics : v2SummaryWorkouts;
            const rows = await this.nameDevices(auth, await this.read(
                auth,
                `SELECT ${v2KeyColumns},r.end_at,s.timezone,${projection} FROM ${table} r ` +
                'CROSS JOIN sync_batches s ON s.batch=r.batch WHERE ' +
                `${filter.sql}${predicate} ORDER BY r.start_at DESC,r.row LIMIT ?`,
                [...filter.values, ...values, limit],
            ));
            return this.nameWords(auth, rows);
        }
        const projection =
            table === 'health_metrics' ? summaryProjectionMetrics : summaryProjectionWorkouts;
        return this.read(
            auth,
            `SELECT r.start_at,r.device_id,r.id,r.end_at,s.timezone,${projection} ` +
            `FROM ${table} r ` +
            'CROSS JOIN sync_batches s ON s.workspace_id=r.workspace_id AND ' +
            `s.export_id=r.export_id WHERE ${filter.sql}${predicate} ORDER BY r.start_at DESC,` +
            'r.device_id COLLATE BINARY,r.id COLLATE BINARY LIMIT ?',
            [...filter.values, ...values, limit],
        );
    }
}
