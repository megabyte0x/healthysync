import { moveWorkspace } from './workspace-migration.mjs';

const concurrencyMax = 16;

// Parses lines of "WORKSPACE TARGET"; blank lines and # comments are ignored.
export function parsePlan(text) {
    const plan = [];
    const seen = new Set();
    for (const raw of text.split('\n')) {
        const line = raw.replace(/#.*/, '').trim();
        if (!line) continue;
        const [id, target, extra] = line.split(/\s+/);
        if (!id || !target || extra !== undefined || seen.has(id)) {
            throw new Error('Invalid move plan');
        }
        seen.add(id);
        plan.push({ id, target });
    }
    return plan;
}

// Runs retained moves from DB with bounded concurrency. Each move keeps the
// per-workspace protocol: lock, drain, fingerprint, copy, verify, flip.
// After the first failure no new move starts; in-flight moves finish.
export async function moveMany(env, plan, concurrency,
    { move = moveWorkspace, report = () => {}, options = {} } = {}) {
    if (!Number.isInteger(concurrency) || concurrency < 1 || concurrency > concurrencyMax) {
        throw new Error('Invalid move concurrency');
    }
    const results = [];
    let next = 0;
    let failed = false;
    async function worker() {
        while (!failed && next < plan.length) {
            const { id, target } = plan[next++];
            try {
                const result = await move(env, id, 'DB', target,
                    { ...options, retainSource: true });
                results.push({ id, target, state: result.state });
                report({ id, target, state: result.state, done: results.length });
            } catch (error) {
                failed = true;
                const message = error instanceof Error ? error.message : 'unknown';
                results.push({ id, target, state: 'failed', message });
                report({ id, target, state: 'failed', message, done: results.length });
            }
        }
    }
    await Promise.all(Array.from({ length: Math.min(concurrency, plan.length) }, worker));
    return { failed, results };
}
