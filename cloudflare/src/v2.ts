import { assert } from './assert';
import { HttpError, type Row } from './store';

// Encoding between the API's text values and a v2 shard's compact columns (MEG-152). Every
// value round-trips exactly: decode(encode(x)) === x for every value the API accepts.

const internalErrorMessage = 'Internal server error';

// Microseconds stay exact in a JavaScript number only within 2^53. Stored timestamps outside
// 1700-01-01 and 2250-12-31 are rejected on a v2 shard rather than rounded.
const microsMin = Date.UTC(1700, 0, 1) * 1000;
const microsMax = Date.UTC(2251, 0, 1) * 1000 - 1;
assert(Number.isSafeInteger(microsMin) && Number.isSafeInteger(microsMax), 'Range is exact');

const storedTimestamp = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})\.(\d{6})Z$/;

// A stored timestamp ('YYYY-MM-DDTHH:MM:SS.ffffffZ') as integer microseconds since the epoch.
export function micros(value: string): number {
    const match = storedTimestamp.exec(value);
    assert(match !== null, 'Stored timestamps are normalized before encoding');
    const seconds = Date.parse(match[1] + 'Z');
    assert(Number.isFinite(seconds), 'A normalized timestamp parses');
    const result = seconds * 1000 + Number(match[2]);
    if (result < microsMin || result > microsMax) {
        throw new HttpError(400, 'Timestamp outside the supported range');
    }
    return result;
}

// Integer microseconds back to the stored timestamp text.
export function stamp(value: number): string {
    assert(Number.isSafeInteger(value), 'Stored microseconds are exact integers');
    const fraction = ((value % 1_000_000) + 1_000_000) % 1_000_000;
    const seconds = (value - fraction) / 1_000_000;
    const text = new Date(seconds * 1000).toISOString().slice(0, 19);
    return `${text}.${String(fraction).padStart(6, '0')}Z`;
}

const upperUuid =
    /^healthkit:([0-9A-F]{8})-([0-9A-F]{4})-([0-9A-F]{4})-([0-9A-F]{4})-([0-9A-F]{12})$/;
const lowerUuid =
    /^healthkit:([0-9a-f]{8})-([0-9a-f]{4})-([0-9a-f]{4})-([0-9a-f]{4})-([0-9a-f]{12})$/;
const lowerFlag = 1;

function hexBytes(hex: string): Uint8Array {
    assert(hex.length === 32, 'A UUID has 32 hex digits');
    const bytes = new Uint8Array(16);
    for (let index = 0; index < 16; index++) {
        bytes[index] = parseInt(hex.slice(index * 2, index * 2 + 2), 16);
    }
    return bytes;
}

function bytesHex(bytes: Uint8Array): string {
    return Array.from(bytes, byte => byte.toString(16).padStart(2, '0')).join('');
}

// A record ID as stored in rid: HealthKit UUIDs as bytes, anything else as its text.
export function encodeId(id: string): Uint8Array | string {
    const upper = upperUuid.exec(id);
    if (upper) {
        return hexBytes(upper.slice(1).join('').toLowerCase());
    }
    const lower = lowerUuid.exec(id);
    if (lower) {
        const bytes = new Uint8Array(17);
        bytes[0] = lowerFlag;
        bytes.set(hexBytes(lower.slice(1).join('')), 1);
        return bytes;
    }
    return id;
}

// D1 returns a BLOB as an array of byte values; a local SQLite driver may return bytes.
export function decodeId(value: unknown): string {
    if (typeof value === 'string') {
        return value;
    }
    const bytes = value instanceof Uint8Array ? value
        : value instanceof ArrayBuffer ? new Uint8Array(value)
            : Array.isArray(value) ? Uint8Array.from(value) : undefined;
    if (bytes === undefined) {
        throw new HttpError(500, internalErrorMessage);
    }
    const lower = bytes.length === 17;
    if (!(bytes.length === 16 || (lower && bytes[0] === lowerFlag))) {
        throw new HttpError(500, internalErrorMessage);
    }
    const hex = bytesHex(lower ? bytes.slice(1) : bytes);
    const uuid = [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20),
        hex.slice(20)].join('-');
    return 'healthkit:' + (lower ? uuid : uuid.toUpperCase());
}

export function encodeMetadata(metadata: string): string | null {
    return metadata === '{}' ? null : metadata;
}

// The source enforced these text lengths; v2 checks them before the text becomes a key.
const textLimits: Record<string, number> = {
    type: 128, unit: 64, activity_type: 128, source_name: 256, source_bundle_id: 256,
};

export function checkText(row: Row) {
    for (const [field, limit] of Object.entries(textLimits)) {
        const value = row[field];
        // SQLite and PostgreSQL count characters, not UTF-16 code units.
        if (typeof value === 'string' && ([...value].length > limit || value.includes('\0'))) {
            throw new HttpError(500, internalErrorMessage);
        }
    }
}

// SQL fragments that turn bound text into a v2 shard's integer keys.
export const v2Sql = {
    wk: '(SELECT wk FROM workspaces WHERE id=?)',
    dev: '(SELECT dev FROM devices WHERE device_id=?)',
    word: '(SELECT sid FROM strings WHERE value=?)',
    source: '(SELECT src FROM sources WHERE name=? AND has_bundle=? AND bundle_id=?)',
    batch: '(SELECT batch FROM sync_batches WHERE workspace_id=? AND export_id=?)',
};

export function sourceValues(name: string, bundle: string | null) {
    return [name, bundle === null ? 0 : 1, bundle ?? ''];
}
