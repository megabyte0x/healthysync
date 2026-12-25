export const workspacesPerSubscription = 5;
const iso = (at: number) => new Date(at).toISOString().slice(0, 19) + 'Z';
const parse = (at: string) => Date.parse(at.replace(/(\.\d{3})\d*Z$/, '$1Z'));

// A workspace is paid for (plus), was made before the launch and still has its notice period
// (grace), or needs a plan (free). There is no trial; its fields stay in the answer as null,
// so that a client that reads them keeps working.
export function planState(plusExpiresAt: string | null, noticeEndsAt: string | null,
    at = Date.now()) {
    const lifetime = plusExpiresAt === 'lifetime';
    const plus = lifetime || (!!plusExpiresAt && parse(plusExpiresAt) > at);
    const hasNotice = !!noticeEndsAt && parse(noticeEndsAt) > at;
    return {
        state: plus ? 'plus' : hasNotice ? 'grace' : 'free',
        trial_ends_at: null,
        plus_expires_at: plus && !lifetime && plusExpiresAt ? iso(parse(plusExpiresAt)) : null,
        archive_at: null,
        history_window_days: null,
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
