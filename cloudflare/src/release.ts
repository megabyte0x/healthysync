export const historyDays = 30;
export const workspacesPerSubscription = 5;
export const dayMs = 86_400_000;
const trialDays = 30;
const graceDays = 14;
const iso = (at: number | null) =>
    at === null ? null : new Date(at).toISOString().slice(0, 19) + 'Z';
const parse = (at: string) => Date.parse(at.replace(/(\.\d{3})\d*Z$/, '$1Z'));

export function planState(createdAt: string, plusExpiresAt: string | null, launchAt?: string,
    at = Date.now()) {
    const lifetime = plusExpiresAt === 'lifetime';
    const plus = lifetime || (!!plusExpiresAt && parse(plusExpiresAt) > at);
    const launch = launchAt ? Date.parse(launchAt) : NaN;
    const trialEnd = Number.isFinite(launch)
        ? Math.max(parse(createdAt), launch) + trialDays * dayMs : null;
    const archiveAt = trialEnd === null ? null : trialEnd + graceDays * dayMs;
    return {
        state: plus ? 'plus' : trialEnd === null || at < trialEnd ? 'trial'
            : archiveAt !== null && at < archiveAt ? 'grace' : 'free',
        trial_ends_at: iso(trialEnd),
        plus_expires_at: plus && !lifetime && plusExpiresAt ? iso(parse(plusExpiresAt)) : null,
        archive_at: plus ? null : iso(archiveAt),
        history_window_days: historyDays,
    };
}

export function countUsage(usage: AnalyticsEngineDataset | undefined, request: Request,
    event: 'request' | 'daily_active', route: string, status: number) {
    const version = request.headers.get('X-App-Version') ?? '';
    usage?.writeDataPoint({
        indexes: [event],
        blobs: [event, route, String(status), /^\d{1,3}(\.\d{1,3}){0,2}$/.test(version)
            ? version : 'other'],
        doubles: [1],
    });
}
