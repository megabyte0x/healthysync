import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import {
    abortMove, bootstrap, moveWorkspace, setRoutingActive, unlockWorkspace,
} from './workspace-migration.mjs';
import { moveMany, parsePlan } from './batch-moves.mjs';
import { abortV2Move, moveToV2 } from './v2-migration.mjs';

const require = createRequire(new URL('../../web/package.json', import.meta.url));
const { getPlatformProxy } = require('wrangler');
const [mode, configPath, action, ...args] = process.argv.slice(2);
const bindings = ['DB', 'DIRECTORY', 'SHARD_1', 'SHARD_2'];

const v2Actions = ['move-to-v2', 'move-to-v2-many', 'abort-v2'];

function argumentCount(action) {
    if (['move', 'move-retain-source', 'abort', 'move-to-v2'].includes(action)) return 3;
    if (['move-retain-source-many', 'move-to-v2-many'].includes(action)) return 2;
    return ['unlock-workspace', 'abort-v2'].includes(action) ? 1 : 0;
}

// Moves the plan's workspaces to v2 one at a time and stops starting moves once the next one
// could pass the write budget, so the month's included writes are never exceeded.
async function moveToV2FromPlan(env, planPath, writes) {
    const plan = parsePlan(await readFile(planPath, 'utf8'));
    const limit = Number(writes);
    if (!Number.isSafeInteger(limit) || limit < 1) throw new Error('Invalid write budget');
    const budget = { used: 0, limit };
    for (const { id, target } of plan) {
        const route = await env.DIRECTORY.prepare(
            'SELECT binding FROM workspace_routes WHERE workspace_id=?').bind(id).first();
        if (!route) throw new Error('Invalid move plan');
        const result = await moveToV2(env, id, route.binding, target, { budget });
        console.log(JSON.stringify({ id, target, state: result.state, writes: budget.used }));
        if (result.state === 'skipped') break;
    }
}

// Prints one JSON line per finished move; exits non-zero if any move failed.
async function moveFromPlan(env, planPath, concurrency) {
    const plan = parsePlan(await readFile(planPath, 'utf8'));
    const { failed } = await moveMany(env, plan, Number(concurrency), {
        report: result => console.log(JSON.stringify(result)),
    });
    if (failed) throw new Error('One or more planned moves failed');
}

async function main() {
    const move = action === 'move' || action === 'move-retain-source';
    if (!['--local', '--team-approved-remote'].includes(mode) || !configPath ||
        !['bootstrap', 'lock', 'unlock', 'move', 'move-retain-source', 'abort',
            'unlock-workspace', 'move-retain-source-many', ...v2Actions].includes(action) ||
        args.length !== argumentCount(action)) {
        console.error('Usage: shard-admin.mjs --local|--team-approved-remote CONFIG.json ' +
            'bootstrap|lock|unlock|move WORKSPACE SOURCE TARGET|' +
            'move-retain-source WORKSPACE DB TARGET|abort WORKSPACE SOURCE TARGET|' +
            'unlock-workspace WORKSPACE|move-retain-source-many PLAN CONCURRENCY|' +
            'move-to-v2 WORKSPACE SOURCE TARGET|move-to-v2-many PLAN WRITE_BUDGET|' +
            'abort-v2 WORKSPACE');
        process.exitCode = 2;
        return;
    }
    const config = JSON.parse(await readFile(configPath, 'utf8'));
    const remote = mode === '--team-approved-remote';
    const databases = config.d1_databases ?? [];
    // A v2 move needs the directory and the shards it names; the other actions keep the four
    // original bindings.
    const required = v2Actions.includes(action)
        ? ['DIRECTORY', ...databases.map(db => db.binding).filter(name => name !== 'DIRECTORY')]
        : bindings;
    const valid = db => typeof db.database_id === 'string' &&
        (!remote || (db.remote === true && !db.database_id.startsWith('00000000-')));
    if ((!v2Actions.includes(action) && databases.length !== bindings.length) ||
        required.length < 2 || required.some(binding =>
            !databases.some(db => db.binding === binding && valid(db)))) {
        throw new Error('Invalid shard-admin binding configuration');
    }
    const proxy = await getPlatformProxy({ configPath, remoteBindings: remote, envFiles: [] });
    try {
        const env = proxy.env;
        if (action === 'bootstrap') await bootstrap(env.DIRECTORY, env.DB);
        if (action === 'lock' || action === 'unlock') {
            await setRoutingActive(env.DIRECTORY, action === 'unlock');
        }
        if (move) {
            const result = await moveWorkspace(env, ...args, {
                retainSource: action === 'move-retain-source',
            });
            console.log(JSON.stringify(result));
        }
        if (action === 'move-retain-source-many') await moveFromPlan(env, ...args);
        if (action === 'abort') await abortMove(env, ...args);
        if (action === 'move-to-v2') console.log(JSON.stringify(await moveToV2(env, ...args)));
        if (action === 'move-to-v2-many') await moveToV2FromPlan(env, ...args);
        if (action === 'abort-v2') await abortV2Move(env, ...args);
        if (action === 'unlock-workspace') await unlockWorkspace(env, ...args);
        console.log(`Shard administration: ${action} complete`);
    } finally {
        await proxy.dispose();
    }
}

try {
    await main();
} catch (error) {
    const message = error instanceof Error ? error.message : '';
    const safe = [
        'Directory must be locked and Worker requests drained',
        'Bootstrap required',
        'Bootstrap or workspace move is incomplete',
        'Invalid move bindings',
        'Invalid shard-admin binding configuration',
        'Workspace route or recorded move does not match',
        'Destination already has an untracked workspace',
        'Unrepresentable column value',
        'Cannot abort after routing has changed',
        'Cannot retain source for a move already in cleanup',
        'Cannot retain source for a move not locked per workspace',
        'Retained cutover moves must originate on DB',
        'Original shard must not be writable',
        'Workspace has undrained Worker requests',
        'Source workspace is missing',
        'No pending retained move to unlock',
        'Invalid move plan',
        'Invalid move concurrency',
        'One or more planned moves failed',
        'Invalid write budget',
        'Unconvertible row',
    ];
    const canPrint = safe.includes(message) ||
        /^(Row count or checksum mismatch|Source changed while locking): [a-z_]+$/.test(message);
    console.error(canPrint ? message : 'Shard administration failed; check the runbook.');
    process.exitCode = 1;
}
