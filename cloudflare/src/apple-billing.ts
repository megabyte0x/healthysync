import { HttpError, wireTimestamp, type Row } from './store';

const appleRootSha256 = '63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179';
const bundleId = 'com.megabyte0x.HealthSync';
const lifetimeProduct = bundleId + '.plus.lifetime';
const hostedPlans = [
    {
        slug: 'hosted_monthly',
        name: 'Hosted Storage Monthly',
        price_cents: 500,
        currency: 'USD',
        interval: 'month',
        display_price: '$5/month',
        apple_product_id: 'monthly',
    },
    {
        slug: 'hosted_yearly',
        name: 'Hosted Storage Yearly',
        price_cents: 1500,
        currency: 'USD',
        interval: 'year',
        display_price: '$15/year',
        apple_product_id: 'yearly_hosted_storage',
    },
];
const products = [
    lifetimeProduct, bundleId + '.plus.yearly', ...hostedPlans.map(plan => plan.apple_product_id),
];
const curves = new Map<string, [string, number]>([
    ['2a8648ce3d030107', ['P-256', 32]],
    ['2b81040022', ['P-384', 48]],
]);
const hashes = new Map([
    ['2a8648ce3d040302', 'SHA-256'],
    ['2a8648ce3d040303', 'SHA-384'],
]);
const base64url = { alphabet: 'base64url' } as const;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const bad = () => new HttpError(400, 'Invalid signed App Store data');
const iso = (at: number) => new Date(at).toISOString().slice(0, 19) + 'Z';

type Bytes = Uint8Array<ArrayBuffer>;
type Certificate = ReturnType<typeof certificate>;

function der(buf: Bytes, at = 0) {
    let length = buf[at + 1];
    let head = 2;
    if (length & 128) {
        const n = length & 127;
        if (n < 1 || n > 4) throw bad();
        length = 0;
        for (let i = 0; i < n; i++) length = length * 256 + buf[at + 2 + i];
        head += n;
    }
    const end = at + head + length;
    if (at + head > buf.length || end > buf.length) throw bad();
    return {
        tag: buf[at], value: buf.subarray(at + head, end), whole: buf.subarray(at, end), end,
    };
}

function children(buf: Bytes) {
    const out = [];
    for (let at = 0; at < buf.length; at = out[out.length - 1].end) out.push(der(buf, at));
    return out;
}

function time(node: ReturnType<typeof der>) {
    const s = decoder.decode(node.value);
    const t = node.tag === 23 ? (Number(s.slice(0, 2)) < 50 ? '20' : '19') + s : s;
    return Date.UTC(+t.slice(0, 4), +t.slice(4, 6) - 1, +t.slice(6, 8),
        +t.slice(8, 10), +t.slice(10, 12), +t.slice(12, 14));
}

function certificate(bytes: Bytes) {
    const [tbs, algorithm, signature] = children(der(bytes).value);
    const fields = children(tbs.value);
    const i = fields[0].tag === 160 ? 1 : 0;
    const validity = children(fields[i + 3].value);
    return {
        tbs: tbs.whole, algorithm: algorithm.value, signature: signature.value.subarray(1),
        spki: fields[i + 5].whole, notBefore: time(validity[0]), notAfter: time(validity[1]),
        extensions: fields.find(field => field.tag === 163)?.value ?? new Uint8Array(),
    };
}

async function publicKey(cert: Certificate) {
    const oid = children(children(der(cert.spki).value)[0].value)[1]?.value.toHex();
    const curve = curves.get(oid);
    if (!curve) throw bad();
    const [namedCurve, size] = curve;
    const key = await crypto.subtle.importKey('spki', cert.spki, { name: 'ECDSA', namedCurve },
        false, ['verify']);
    return { key, size };
}

function rawSignature(signature: Bytes, size: number) {
    const out = new Uint8Array(size * 2);
    children(der(signature).value).forEach(({ value }, i) => {
        const padding = Math.max(0, value.length - size);
        if (i > 1 || value.subarray(0, padding).some(byte => byte !== 0)) throw bad();
        const tail = value.subarray(padding);
        out.set(tail, i * size + size - tail.length);
    });
    return out;
}

function hasOid(extensions: Bytes, oid: string) {
    return [...extensions.toHex().matchAll(new RegExp('060a' + oid, 'g'))]
        .some(match => match.index % 2 === 0);
}

async function verifyChain(ders: Bytes[], at: number) {
    const certs = ders.map(certificate);
    const root = await crypto.subtle.digest('SHA-256', ders[ders.length - 1]);
    if (new Uint8Array(root).toHex() !== appleRootSha256) throw bad();
    for (const [i, cert] of certs.entries()) {
        if (at < cert.notBefore || at > cert.notAfter) throw bad();
        const { key, size } = await publicKey(certs[Math.min(i + 1, certs.length - 1)]);
        const hash = hashes.get(children(cert.algorithm)[0].value.toHex());
        if (!hash || !await crypto.subtle.verify({ name: 'ECDSA', hash }, key,
            rawSignature(cert.signature, size), cert.tbs)) throw bad();
    }
    return certs;
}

export async function verifyAppleJws(jws: unknown): Promise<Row> {
    try {
        const parts = typeof jws === 'string' ? jws.split('.') : [];
        if (parts.length !== 3) throw bad();
        const header = JSON.parse(decoder.decode(Uint8Array.fromBase64(parts[0], base64url)));
        const payload = JSON.parse(decoder.decode(Uint8Array.fromBase64(parts[1], base64url)));
        if (header.alg !== 'ES256' || !Array.isArray(header.x5c) || header.x5c.length !== 3 ||
            typeof payload !== 'object' || payload === null) throw bad();
        const signedDate = Number(payload.signedDate);
        const [leaf, intermediate] = await verifyChain(
            header.x5c.map((cert: string) => Uint8Array.fromBase64(cert)),
            Number.isFinite(signedDate) ? signedDate : Date.now(),
        );
        if (!hasOid(leaf.extensions, '2a864886f76364060b01') ||
            !hasOid(intermediate.extensions, '2a864886f76364060201')) throw bad();
        const signature = Uint8Array.fromBase64(parts[2], base64url);
        if (signature.length !== 64 || !await crypto.subtle.verify(
            { name: 'ECDSA', hash: 'SHA-256' }, (await publicKey(leaf)).key, signature,
            encoder.encode(parts[0] + '.' + parts[1]),
        )) throw bad();
        return payload;
    } catch (error) {
        throw error instanceof HttpError ? error : bad();
    }
}

export function entitlement(transaction: Row) {
    const lifetime = transaction.productId === lifetimeProduct;
    if (transaction.bundleId !== bundleId || !products.includes(transaction.productId) ||
        !['Production', 'Sandbox'].includes(transaction.environment) ||
        typeof transaction.originalTransactionId !== 'string' ||
        !Number.isFinite(Number(transaction.signedDate)) ||
        (!lifetime && !Number.isFinite(Number(transaction.expiresDate)))) throw bad();
    const at = (value: unknown) => value == null ? null : iso(Number(value));
    return {
        original_transaction_id: transaction.originalTransactionId,
        product_id: transaction.productId,
        environment: transaction.environment,
        expires_at: lifetime ? null : at(transaction.expiresDate),
        revoked_at: at(transaction.revocationDate),
        signed_at: at(transaction.signedDate),
    };
}

export function appleBillingStatus(workspaceId: string, expiry: string | null) {
    const active = expiry === 'lifetime' || (expiry !== null && Date.parse(expiry) > Date.now());
    return {
        workspace_id: workspaceId,
        enforcement_mode: 'disabled',
        access_allowed: true,
        billing_status: active ? 'active' : 'unpaid',
        billing_provider: active ? 'apple' : 'none',
        plan_slug: null,
        grace_ends_at: null,
        current_period_end: active && expiry !== null && expiry !== 'lifetime'
            ? wireTimestamp(expiry) : null,
        cancel_at_period_end: false,
        has_customer_portal: false,
        plans: hostedPlans,
    };
}
