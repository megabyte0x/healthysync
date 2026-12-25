// Goal: prove that the Worker's schema v2 codec (MEG-152) stores every record ID and timestamp
// form it accepts in a way that reads back exactly, and refuses timestamps outside its range.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { test } from 'node:test';

const require = createRequire(new URL('../../web/package.json', import.meta.url));
const { build } = require('esbuild');
const bundled = await build({
    entryPoints: [new URL('../src/v2.ts', import.meta.url).pathname],
    bundle: true, write: false, format: 'esm', platform: 'neutral', logLevel: 'silent',
});
const { decodeId, encodeId, micros, stamp } =
    await import('data:text/javascript,' + encodeURIComponent(bundled.outputFiles[0].text));

const upper = 'healthkit:0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0';
const lower = 'healthkit:0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f1';

test('the v2 codec round-trips every ID and timestamp form exactly', () => {
    for (const id of [upper, lower, 'custom-é-😀', 'healthkit:aggregate:steps:2026-01-01',
        'healthkit:0F1E2D3C-4B5A-6978-8796-a5b4c3d2e1f0']) {
        assert.equal(decodeId(encodeId(id)), id);
    }
    assert.equal(encodeId(upper).length, 16);
    assert.equal(encodeId(lower).length, 17);
    for (const value of ['2026-03-08T06:30:00.000001Z', '1700-01-01T00:00:00.000000Z',
        '1969-12-31T23:59:59.999999Z', '2250-12-31T23:59:59.999999Z']) {
        assert.equal(stamp(micros(value)), value);
    }
    assert.throws(() => micros('1699-12-31T23:59:59.999999Z'), /outside the supported range/);
});
