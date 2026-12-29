// Goal: run the schema v2 moves (MEG-152) inside Cloudflare, beside the databases, so that no
// operator machine or long-lived API token handles production rows. It is a Workflow with no
// public route: an instance starts only through Cloudflare's API, with a source binding, a target
// binding and a write budget. Each workspace is one durable step that reuses the tested mover.
// This Worker and the mover scripts stay off main; it is deployed only for a planned move.
import { WorkflowEntrypoint } from 'cloudflare:workers';
import { abortV2Move, moveToV2 } from '../scripts/v2-migration.mjs';

const drainMsDefault = 120_000;
const workspacesMax = 5000;
const writeBudgetMax = 50_000_000;
const bindingPattern = /^SHARD_[A-Z0-9_]+$/;

function assert(condition, message) {
    if (!condition) throw new Error(message);
}

function checked(env, payload) {
    const { action = 'move', source, target, budget, workspace } = payload ?? {};
    assert(['move', 'abort'].includes(action), 'Unknown action');
    if (action === 'abort') {
        assert(typeof workspace === 'string' && workspace.length > 0, 'A workspace is required');
        return { action, workspace };
    }
    for (const binding of [source, target]) {
        assert(typeof binding === 'string' && bindingPattern.test(binding),
            'Invalid move bindings');
        assert(typeof env[binding]?.prepare === 'function', 'Invalid move bindings');
    }
    assert(source !== target, 'Invalid move bindings');
    assert(Number.isSafeInteger(budget) && budget > 0 && budget <= writeBudgetMax,
        'Invalid write budget');
    return { action, source, target, budget };
}

const wait = ms => new Promise(resolve => setTimeout(resolve, ms));

export class V2Move extends WorkflowEntrypoint {
    async run(event, step) {
        const params = checked(this.env, event.payload);
        if (params.action === 'abort') {
            await step.do(`abort ${params.workspace}`, { retries: { limit: 0, delay: '1 second' } },
                () => abortV2Move(this.env, params.workspace));
            return { aborted: params.workspace };
        }
        const { source, target, budget } = params;
        const plan = await step.do('plan', async () => {
            const { results } = await this.env.DIRECTORY.prepare(
                'SELECT workspace_id FROM workspace_routes WHERE binding=? ' +
                'ORDER BY workspace_id LIMIT ?',
            ).bind(source, workspacesMax + 1).all();
            assert(results.length <= workspacesMax, 'Too many workspaces for one run');
            return results.map(row => row.workspace_id);
        });
        const drainMs = Number(this.env.MOVE_DRAIN_MS ?? drainMsDefault);
        let used = 0;
        let moved = 0;
        for (const id of plan) {
            // A failed step retries; the mover resumes, and rows already copied write nothing.
            const result = await step.do(`move ${id}`, {
                retries: { limit: 2, delay: '1 minute', backoff: 'constant' },
                timeout: '1 hour',
            }, async () => {
                const spent = { used: 0, limit: budget - used };
                const outcome = await moveToV2(this.env, id, source, target,
                    { budget: spent, drain: () => wait(drainMs) });
                return { state: outcome.state, writes: spent.used };
            });
            used += result.writes;
            if (result.state === 'skipped') {
                return { moved, left: plan.length - moved, stoppedAt: id, writes: used };
            }
            moved++;
        }
        return { moved, left: 0, writes: used };
    }
}

export default {
    fetch() {
        return new Response('Not found', { status: 404 });
    },
};
