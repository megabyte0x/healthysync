import { assert } from './assert';
import { HttpError, byteLength, type Row } from './store';
import type { SourceCollation } from './collation';

// Daily summaries are computed in the Worker from a bounded scan of records, so that they match
// the PostgreSQL source exactly: the same local dates, the same preference for daily aggregates
// and the same order, including ties that ICU considers equal.

// Each distinct time zone keeps one formatter. The cache is bounded because zones come from
// clients; a zone beyond the limit is formatted without being cached.
const formattersCountMax = 128;

const summaryCapacityMessage = 'Summary capacity exceeded; narrow the requested range';

export class LocalDates {
    private readonly formatters = new Map<string, Intl.DateTimeFormat>();

    get(value: string, timezone: string): string {
        const date = new Date(value);
        if (Number.isNaN(date.getTime())) {
            return value.slice(0, 10);
        }
        // An unknown zone falls back to UTC, as the source did.
        const formatter = this.formatter(timezone || 'UTC') ?? this.formatter('UTC');
        assert(formatter !== undefined, 'UTC is always a supported time zone');
        const parts = Object.fromEntries(formatter.formatToParts(date).map(p => [p.type, p.value]));
        assert(parts.month !== undefined, 'The formatter always writes a month');
        assert(parts.day !== undefined, 'The formatter always writes a day');
        return `${parts.year}-${parts.month}-${parts.day}`;
    }

    // Returns undefined when the runtime does not know the zone.
    private formatter(zone: string): Intl.DateTimeFormat | undefined {
        const cached = this.formatters.get(zone);
        if (cached !== undefined) {
            return cached;
        }
        let formatter: Intl.DateTimeFormat;
        try {
            formatter = new Intl.DateTimeFormat('en', {
                timeZone: zone,
                year: 'numeric',
                month: '2-digit',
                day: '2-digit',
            });
        } catch {
            // The only failure is a RangeError for a zone that the runtime does not know, which
            // the caller handles by falling back to UTC.
            return undefined;
        }
        if (this.formatters.size < formattersCountMax) {
            this.formatters.set(zone, formatter);
        }
        assert(this.formatters.size <= formattersCountMax, 'Formatter cache stays bounded');
        return formatter;
    }
}

type RecordOrder = { start_at: string; device_id: string; id: string };

function recordOrder(row: Row): RecordOrder {
    return { start_at: row.start_at, device_id: row.device_id, id: row.id };
}

type Stats = {
    count: number;
    sum: number;
    min: number;
    max: number;
};

function statsEmpty(): Stats {
    return { count: 0, sum: 0, min: Infinity, max: -Infinity };
}

function statsAdd(stats: Stats, value: number) {
    const countBefore = stats.count;
    stats.count++;
    stats.sum += value;
    stats.min = Math.min(stats.min, value);
    stats.max = Math.max(stats.max, value);
    assert(stats.count === countBefore + 1, 'Adding a value counts it once');
}

function statsMerge(target: Stats, source: Stats) {
    const countExpected = target.count + source.count;
    target.count += source.count;
    target.sum += source.sum;
    target.min = Math.min(target.min, source.min);
    target.max = Math.max(target.max, source.max);
    assert(target.count === countExpected, 'Merging adds both counts');
}

// A daily aggregate is preferred over raw samples only when its ID names exactly its own type
// and a real calendar day, and its metadata says it aggregates one day.
function isDailyAggregate(row: Row): boolean {
    if (!row.preferred) {
        return false;
    }
    if (row.type.includes(':')) {
        return false;
    }
    const prefix = `healthkit:aggregate:${row.type}:`;
    if (!row.id.startsWith(prefix)) {
        return false;
    }
    const day = row.id.slice(prefix.length);
    if (!/^(?!0000)\d{4}-\d{2}-\d{2}$/.test(day)) {
        return false;
    }
    const date = new Date(day);
    if (!Number.isFinite(date.getTime())) {
        return false;
    }
    return date.toISOString().slice(0, 10) === day;
}

type MetricGroup = { key: string[]; first: RecordOrder; raw: Stats; preferred: Stats };

type WorkoutGroup = {
    key: string[];
    first: RecordOrder;
    count: number;
    duration: number;
    distance: Stats;
    total: Stats;
    active: Stats;
};

type CombinedGroup = { key: string[]; first: RecordOrder; stats: Stats };

const workoutOptionalFields = [
    ['distance_meters', 'distance'],
    ['total_energy_kcal', 'total'],
    ['active_energy_kcal', 'active'],
] as const;

export class Summaries {
    private metrics = new Map<string, MetricGroup>();
    private workouts = new Map<string, WorkoutGroup>();
    private keyBytes = 0;

    constructor(
        private dates: LocalDates,
        private groupsCountMax: number,
        private keyBytesMax: number,
        private collation: SourceCollation,
    ) {
        assert(Number.isInteger(groupsCountMax), 'Group limit is an integer');
        assert(groupsCountMax > 0, 'Group limit is positive');
        assert(keyBytesMax > 0, 'Group key byte limit is positive');
    }

    get groupKeyBytes() {
        return this.keyBytes;
    }

    get groupCount() {
        return this.metrics.size + this.workouts.size;
    }

    metric(row: Row) {
        const key = [this.dates.get(row.start_at, row.timezone), row.type, row.unit, row.device_id];
        const id = JSON.stringify(key);
        let group = this.metrics.get(id);
        if (group === undefined) {
            group = { key, first: recordOrder(row), raw: statsEmpty(), preferred: statsEmpty() };
            this.metrics.set(id, group);
            this.check(byteLength(key) + byteLength(group.first));
        }
        this.retainFirst(group, row);
        statsAdd(isDailyAggregate(row) ? group.preferred : group.raw, Number(row.value));
        assert(this.metrics.get(id) === group, 'The metric group stays registered');
    }

    workout(row: Row) {
        const key = [this.dates.get(row.start_at, row.timezone), row.activity_type];
        const id = JSON.stringify(key);
        let group = this.workouts.get(id);
        if (group === undefined) {
            group = {
                key,
                first: recordOrder(row),
                count: 0,
                duration: 0,
                distance: statsEmpty(),
                total: statsEmpty(),
                active: statsEmpty(),
            };
            this.workouts.set(id, group);
            this.check(byteLength(key) + byteLength(group.first));
        }
        this.retainFirst(group, row);
        group.count++;
        group.duration += Number(row.duration_seconds);
        for (const [field, target] of workoutOptionalFields) {
            if (row[field] !== null) {
                statsAdd(group[target], Number(row[field]));
            }
        }
        assert(group.count > 0, 'A workout group counts its workout');
    }

    finish() {
        const combined = this.combineDevices();
        const metricGroups = this.sorted(combined.values());
        const workoutGroups = this.sorted(this.workouts.values());
        assert(metricGroups.length === combined.size, 'Sorting keeps every metric group');
        assert(workoutGroups.length === this.workouts.size, 'Sorting keeps every workout group');
        return {
            metric_daily_summaries: metricGroups.map(summaryMetric),
            workout_daily_summaries: workoutGroups.map(summaryWorkout),
        };
    }

    // Metric groups are counted per device but reported per date, type and unit. A device's
    // daily aggregates replace its raw samples; otherwise its raw samples count.
    private combineDevices(): Map<string, CombinedGroup> {
        const combined = new Map<string, CombinedGroup>();
        for (const group of this.metrics.values()) {
            const key = group.key.slice(0, 3);
            const id = JSON.stringify(key);
            let target = combined.get(id);
            if (target === undefined) {
                target = { key, first: group.first, stats: statsEmpty() };
                combined.set(id, target);
            }
            if (this.compareRecords(group.first, target.first) < 0) {
                target.first = group.first;
            }
            statsMerge(target.stats, group.preferred.count ? group.preferred : group.raw);
            assert(target.stats.count > 0, 'Every combined group has a sample');
        }
        assert(combined.size <= this.metrics.size, 'Combining never adds groups');
        return combined;
    }

    // v10's stable summary sort retains first appearance in public record order on ICU ties.
    // Use every raw row to establish that order, even when daily preference suppresses its value.
    // localeCompare keeps the runtime's default locale, as the source did.
    private sorted<T extends { key: string[]; first: RecordOrder }>(values: Iterable<T>): T[] {
        return [...values].sort((left, right) => {
            const order = left.key.join('\u0000').localeCompare(right.key.join('\u0000'));
            if (order !== 0) {
                return order;
            }
            return this.compareRecords(left.first, right.first);
        });
    }

    private check(bytes: number) {
        this.keyBytes += bytes;
        if (this.metrics.size + this.workouts.size > this.groupsCountMax) {
            throw new HttpError(503, summaryCapacityMessage);
        }
        if (this.keyBytes > this.keyBytesMax) {
            throw new HttpError(503, summaryCapacityMessage);
        }
    }

    // Public record order: newest start first, then source collation of device and ID.
    private compareRecords(left: RecordOrder, right: RecordOrder): number {
        if (left.start_at !== right.start_at) {
            return left.start_at > right.start_at ? -1 : 1;
        }
        return this.collation.key(left, right);
    }

    private retainFirst(group: { first: RecordOrder }, row: Row) {
        if (this.compareRecords(row as RecordOrder, group.first) < 0) {
            const next = recordOrder(row);
            this.check(byteLength(next) - byteLength(group.first));
            group.first = next;
        }
        assert(typeof group.first === 'object', 'A group always keeps its first record');
    }
}

function summaryMetric({ key: [local_date, type, unit], stats }: CombinedGroup) {
    assert(stats.count > 0, 'A metric summary averages at least one sample');
    return {
        local_date,
        type,
        unit,
        sample_count: stats.count,
        total_value: stats.sum,
        average_value: stats.sum / stats.count,
        minimum_value: stats.min,
        maximum_value: stats.max,
    };
}

function summaryWorkout(group: WorkoutGroup) {
    assert(group.count > 0, 'A workout summary counts at least one workout');
    return {
        local_date: group.key[0],
        activity_type: group.key[1],
        workout_count: group.count,
        duration_minutes: group.duration / 60,
        distance_km: group.distance.count ? group.distance.sum / 1000 : null,
        total_energy_kcal: group.total.count ? group.total.sum : null,
        active_energy_kcal: group.active.count ? group.active.sum : null,
    };
}
