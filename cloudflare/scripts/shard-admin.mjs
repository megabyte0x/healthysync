import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import {
    abortMove, bootstrap, moveWorkspace, setRoutingActive, unlockWorkspace,
} from './workspace-migration.mjs';
import { moveMany, parsePlan } from './batch-moves.mjs';

const require = createRequire(new URL('../../web/package.json', import.meta.url));
const { getPlatformProxy } = require('wrangler');
const [mode, configPath, action, ...args] = process.argv.slice(2);
const bindings = ['DB', 'DIRECTORY', 'SHARD_1', 'SHARD_2'];

function argumentCount(action) {
    if (['move', 'move-retain-source', 'abort'].includes(action)) return 3;
    if (action === 'move-retain-source-many') return 2;
    return action === 'unlock-workspace' ? 1 : 0;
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
            'unlock-workspace', 'move-retain-source-many'].includes(action) ||
        args.length !== argumentCount(action)) {
        console.error('Usage: shard-admin.mjs --local|--team-approved-remote CONFIG.json ' +
            'bootstrap|lock|unlock|move WORKSPACE SOURCE TARGET|' +
            'move-retain-source WORKSPACE DB TARGET|abort WORKSPACE SOURCE TARGET|' +
            'unlock-workspace WORKSPACE|move-retain-source-many PLAN CONCURRENCY');
        process.exitCode = 2;
        return;
    }
    const config = JSON.parse(await readFile(configPath, 'utf8'));
    const remote = mode === '--team-approved-remote';
    const databases = config.d1_databases ?? [];
    if (databases.length !== bindings.length || bindings.some(binding =>
        !databases.some(db => db.binding === binding && typeof db.database_id === 'string' &&
            (!remote || (db.remote === true && !db.database_id.startsWith('00000000-')))))) {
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
    ];
    const canPrint = safe.includes(message) ||
        /^(Row count or checksum mismatch|Source changed while locking): [a-z_]+$/.test(message);
    console.error(canPrint ? message : 'Shard administration failed; check the runbook.');
    process.exitCode = 1;
}
