import assert from 'node:assert/strict';
import { test } from 'node:test';
import { moveMany, parsePlan } from '../scripts/batch-moves.mjs';

test('move plans parse one workspace and target per line and reject duplicates', () => {
    assert.deepEqual(parsePlan('# plan\nwk_a SHARD_1\n\n wk_b  SHARD_2 # big\n'), [
        { id: 'wk_a', target: 'SHARD_1' }, { id: 'wk_b', target: 'SHARD_2' },
    ]);
    assert.throws(() => parsePlan('wk_a SHARD_1\nwk_a SHARD_2'), /Invalid move plan/);
    assert.throws(() => parsePlan('wk_a'), /Invalid move plan/);
    assert.throws(() => parsePlan('wk_a SHARD_1 extra'), /Invalid move plan/);
});

test('batched retained moves stay within the concurrency bound', async () => {
    const plan = Array.from({ length: 10 }, (_, i) => ({ id: `wk_${i}`, target: 'SHARD_2' }));
    let running = 0;
    let peak = 0;
    const calls = [];
    const move = async (env, id, source, target, options) => {
        calls.push({ id, source, target, retainSource: options.retainSource });
        running += 1;
        peak = Math.max(peak, running);
        await new Promise(resolve => setTimeout(resolve, 5));
        running -= 1;
        return { state: 'complete' };
    };
    const { failed, results } = await moveMany({}, plan, 3, { move });
    assert.equal(failed, false);
    assert.equal(results.length, 10);
    assert.equal(peak, 3);
    assert.ok(calls.every(call => call.source === 'DB' && call.retainSource === true));
    await assert.rejects(moveMany({}, plan, 0, { move }), /Invalid move concurrency/);
});

test('batched retained moves start nothing new after a failure', async () => {
    const plan = Array.from({ length: 10 }, (_, i) => ({ id: `wk_${i}`, target: 'SHARD_1' }));
    const started = [];
    const move = async (env, id) => {
        started.push(id);
        await new Promise(resolve => setTimeout(resolve, id === 'wk_1' ? 1 : 10));
        if (id === 'wk_1') throw new Error('Row count or checksum mismatch: health_metrics');
        return { state: 'complete' };
    };
    const { failed, results } = await moveMany({}, plan, 2, { move });
    assert.equal(failed, true);
    assert.deepEqual(started, ['wk_0', 'wk_1']);
    assert.deepEqual(results.find(result => result.id === 'wk_1'), {
        id: 'wk_1', target: 'SHARD_1', state: 'failed',
        message: 'Row count or checksum mismatch: health_metrics',
    });
});

test('batched retained moves retry transport failures but not verification failures', async () => {
    const calls = new Map();
    const move = async (env, id) => {
        calls.set(id, (calls.get(id) ?? 0) + 1);
        if (id === 'wk_flaky' && calls.get(id) === 1) {
            throw new Error('D1_ERROR: Network connection lost.');
        }
        if (id === 'wk_bad') throw new Error('Row count or checksum mismatch: health_metrics');
        return { state: 'complete' };
    };
    const flaky = await moveMany({}, [{ id: 'wk_flaky', target: 'SHARD_1' }], 1, { move });
    assert.equal(flaky.failed, false);
    assert.equal(calls.get('wk_flaky'), 2);
    const bad = await moveMany({}, [{ id: 'wk_bad', target: 'SHARD_1' }], 1, { move });
    assert.equal(bad.failed, true);
    assert.equal(calls.get('wk_bad'), 1);
});
