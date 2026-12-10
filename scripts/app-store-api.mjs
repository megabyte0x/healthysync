import assert from 'node:assert/strict';
import { sign } from 'node:crypto';

// A minimal App Store Connect API client for the release scripts. It signs one short-lived JWT,
// talks only to Apple's API host, allows only read and update methods, and never puts response
// bodies or credentials into its errors, because CI logs are visible to every collaborator.

export const appId = '6776575569';

// Apple accepts tokens that live at most 20 minutes; ten minutes covers one release step.
const tokenLifetimeSeconds = 600;
const requestTimeoutMilliseconds = 30_000;
const apiOrigin = 'https://api.appstoreconnect.apple.com';
const methodsAllowed = ['GET', 'POST', 'PATCH'];
const pathPattern = /^[a-zA-Z0-9_/-]+$/;

export function appStoreAPI(env = process.env) {
    const token = appStoreToken(env);
    if (env.GITHUB_ACTIONS === 'true') {
        process.stdout.write(`::add-mask::${token}\n`);
    }
    return async (path, { query = {}, method = 'GET', data } = {}) => {
        // A path or method outside the allowlist could reach another host or delete data.
        if (!pathPattern.test(path)) {
            throw new Error('Unsupported App Store API request');
        }
        if (!methodsAllowed.includes(method)) {
            throw new Error('Unsupported App Store API request');
        }
        const url = new URL(`${apiOrigin}/v1/${path}`);
        assert.equal(url.origin, apiOrigin, 'Requests stay on the App Store Connect host');
        url.search = new URLSearchParams(query).toString();
        const response = await fetch(url, {
            method,
            headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
            body: data ? JSON.stringify({ data }) : undefined,
            redirect: 'error',
            signal: AbortSignal.timeout(requestTimeoutMilliseconds),
        });
        if (!response.ok) {
            throw await appStoreError(response);
        }
        return response.status === 204 ? {} : response.json();
    };
}

function appStoreToken(env) {
    const encode = value => Buffer.from(JSON.stringify(value)).toString('base64url');
    const now = Math.floor(Date.now() / 1000);
    const header = { alg: 'ES256', kid: env.APP_STORE_CONNECT_API_KEY_ID, typ: 'JWT' };
    const claims = {
        iss: env.APP_STORE_CONNECT_API_ISSUER_ID,
        iat: now,
        exp: now + tokenLifetimeSeconds,
        aud: 'appstoreconnect-v1',
    };
    const message = `${encode(header)}.${encode(claims)}`;
    const signature = sign('sha256', Buffer.from(message), {
        key: env.APP_STORE_CONNECT_API_PRIVATE_KEY.replace(/\\n/g, '\n'),
        dsaEncoding: 'ieee-p1363',
    }).toString('base64url');
    const token = `${message}.${signature}`;
    assert.equal(token.split('.').length, 3, 'A JWT has a header, claims and a signature');
    assert(claims.exp > claims.iat, 'The token expires after it is issued');
    return token;
}

// Reports only Apple's error codes and pointers: details can echo private request data.
async function appStoreError(response) {
    // An error body that is not JSON still reports the status, so its parse failure is ignored.
    const body = await response.json().catch(() => ({}));
    const errors = (body.errors ?? []).map(e => `${e.code} ${e.source?.pointer ?? ''}`);
    const error = new Error(`App Store API HTTP ${response.status}: ${errors.join('; ')}`);
    error.status = response.status;
    return error;
}
