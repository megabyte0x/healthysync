import { assert } from './assert';

// A per-isolate cache of serialized summary results. Every limit is fixed up front, so that the
// cache can never grow without bound: total UTF-8 bytes, bytes per entry, entry count and age.
// Entries are kept in least recently used order, which a Map gives by insertion order.

type Entry = { body: string; groups: number; keyBytes: number; expiresAt: number; bytes: number };

type Limits = { bytes: number; entryBytes: number; entries: number; ttlMs: number };

const limitsDefault: Limits = {
    bytes: 8 * 1024 * 1024,
    entryBytes: 1024 * 1024,
    entries: 128,
    ttlMs: 60_000,
};

const encoder = new TextEncoder();

export class SummaryCache {
    private entries = new Map<string, Entry>();
    private bytes = 0;

    constructor(private limits: Limits = { ...limitsDefault }, private clock = Date.now) {
        assert(limits.bytes > 0, 'Cache byte limit is positive');
        assert(limits.entryBytes > 0, 'Cache entry byte limit is positive');
        assert(limits.entries > 0, 'Cache entry count limit is positive');
        assert(limits.ttlMs > 0, 'Cache lifetime is positive');
    }

    get(key: string) {
        const entry = this.entries.get(key);
        if (entry === undefined) {
            return undefined;
        }
        this.remove(key);
        // A hit does not extend the lifetime, so a result is never served past its first expiry.
        if (entry.expiresAt <= this.clock()) {
            return undefined;
        }
        this.entries.set(key, entry);
        this.bytes += entry.bytes;
        this.assertWithinLimits();
        return entry;
    }

    put(key: string, body: string, groups: number, keyBytes: number) {
        this.remove(key);
        // UTF-8 never takes fewer bytes than UTF-16 code units, so this rejects oversized results
        // before paying to encode them.
        if (key.length + body.length > this.limits.entryBytes) {
            return;
        }
        const bytes = encoder.encode(key).length + encoder.encode(body).length;
        if (bytes > this.limits.entryBytes) {
            return;
        }
        if (bytes > this.limits.bytes) {
            return;
        }
        this.removeExpired();
        this.evictFor(bytes);
        const expiresAt = this.clock() + this.limits.ttlMs;
        this.entries.set(key, { body, groups, keyBytes, bytes, expiresAt });
        this.bytes += bytes;
        this.assertWithinLimits();
    }

    private removeExpired() {
        const time = this.clock();
        // Deleting the current key while iterating a Map is safe and visits each key once.
        for (const [existing, entry] of this.entries) {
            if (entry.expiresAt <= time) {
                this.remove(existing);
            }
        }
    }

    // Evicts least recently used entries until an entry of `bytes` fits both limits.
    private evictFor(bytes: number) {
        const evictionsMax = this.entries.size;
        for (let evictions = 0; evictions < evictionsMax; evictions++) {
            const fitsBytes = this.bytes + bytes <= this.limits.bytes;
            const fitsEntries = this.entries.size < this.limits.entries;
            if (fitsBytes && fitsEntries) {
                break;
            }
            const oldest = this.entries.keys().next();
            assert(!oldest.done, 'A non-empty cache has an oldest entry');
            this.remove(oldest.value);
        }
        assert(this.entries.size < this.limits.entries, 'Eviction leaves room for an entry');
        assert(this.bytes + bytes <= this.limits.bytes, 'Eviction leaves room for the bytes');
    }

    private remove(key: string) {
        const entry = this.entries.get(key);
        if (entry !== undefined) {
            this.bytes -= entry.bytes;
        }
        this.entries.delete(key);
        assert(this.bytes >= 0, 'Cached byte count is never negative');
    }

    private assertWithinLimits() {
        assert(this.entries.size <= this.limits.entries, 'Cache holds at most its entry limit');
        assert(this.bytes <= this.limits.bytes, 'Cache holds at most its byte limit');
    }
}
