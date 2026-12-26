#!/usr/bin/env node
// Creates (or updates) the HealthSync Plus products in Dodo Payments.
//
// - One license-key entitlement, so Dodo emails a code that the website turns into the
//   link that opens the iOS app.
// - A $5 monthly and a $15 yearly subscription, both with purchasing power parity (PPP) on.
//   Dodo then charges each buyer a share of the list price based on their billing country, using
//   the business-wide country percentages under Settings -> Pricing. PPP needs Adaptive Currency.
//
// It is safe to run again: products are found by their healthsync_plan metadata and updated.
// Test mode is the default. Live mode needs both DODO_PAYMENTS_ENVIRONMENT=live_mode and --live.
//
//   DODO_PAYMENTS_API_KEY=... node cloudflare/scripts/dodo-setup-products.mjs
import DodoPayments from 'dodopayments';

const entitlementName = 'HealthSync Plus license';
const activationMessage = 'On the iPhone with HealthSync, open ' +
    'https://healthysync.app/billing/success and paste this key there. The page opens the app ' +
    'and turns on Plus.';
const plans = [
    { slug: 'hosted_monthly', name: 'HealthSync Plus Monthly', price: 500, every: 'Month',
        env: 'DODO_PRODUCT_ID_MONTHLY' },
    { slug: 'hosted_yearly', name: 'HealthSync Plus Yearly', price: 1500, every: 'Year',
        env: 'DODO_PRODUCT_ID_YEARLY' },
];

function client() {
    const environment = process.env.DODO_PAYMENTS_ENVIRONMENT === 'live_mode'
        ? 'live_mode' : 'test_mode';
    const apiKey = (process.env.DODO_PAYMENTS_API_KEY ?? '').trim();
    if (!apiKey) {
        throw new Error('Set DODO_PAYMENTS_API_KEY to a key for the HealthSync business.');
    }
    if (environment === 'live_mode' && !process.argv.includes('--live')) {
        throw new Error('Live mode creates real products. Pass --live once launch is approved.');
    }
    return { dodo: new DodoPayments({ bearerToken: apiKey, environment }), environment };
}

async function licenseEntitlement(dodo) {
    // One activation: the Worker binds a key to one HealthSync billing workspace.
    // No duration: a subscription's key lasts as long as the subscription.
    const integration_config = { activations_limit: 1, activation_message: activationMessage };
    for await (const item of dodo.entitlements.list({ integration_type: 'license_key' })) {
        if (item.name === entitlementName) {
            await dodo.entitlements.update(item.id, { integration_config });
            return item.id;
        }
    }
    const created = await dodo.entitlements.create({
        name: entitlementName,
        integration_type: 'license_key',
        integration_config,
    });
    return created.id;
}

function recurringPrice(plan) {
    return {
        type: 'recurring_price',
        currency: 'USD',
        price: plan.price,
        discount: 0,
        payment_frequency_count: 1,
        payment_frequency_interval: plan.every,
        // Dodo's recommended open-ended subscription length.
        subscription_period_count: 20,
        subscription_period_interval: 'Year',
        tax_inclusive: false,
        purchasing_power_parity: true,
    };
}

async function existingProducts(dodo) {
    const bySlug = new Map();
    for await (const product of dodo.products.list({ recurring: true })) {
        const slug = product.metadata?.healthsync_plan;
        if (typeof slug === 'string' && !bySlug.has(slug)) {
            bySlug.set(slug, product.product_id);
        }
    }
    return bySlug;
}

async function upsertProduct(dodo, plan, existingId, entitlementId) {
    const fields = {
        name: plan.name,
        description: 'Hosted storage for HealthSync, the Apple Health sync app.',
        tax_category: 'saas',
        price: recurringPrice(plan),
        metadata: { healthsync_plan: plan.slug },
        entitlements: [{ entitlement_id: entitlementId }],
    };
    if (existingId) {
        await dodo.products.update(existingId, fields);
        return existingId;
    }
    const created = await dodo.products.create(fields);
    return created.product_id;
}

async function main() {
    const { dodo, environment } = client();
    const entitlementId = await licenseEntitlement(dodo);
    const existing = await existingProducts(dodo);
    const lines = [];
    for (const plan of plans) {
        const id = await upsertProduct(dodo, plan, existing.get(plan.slug), entitlementId);
        lines.push(`${plan.env}=${id}`);
    }
    console.log(`Dodo ${environment}: license entitlement ${entitlementId}`);
    console.log(lines.join('\n'));
}

main().catch((error) => {
    const text = String(error?.message ?? error);
    if (text.includes('ppp_not_enabled_for_business')) {
        console.error('Turn on Adaptive Currency in Dodo (Settings -> Pricing), then run again.');
    } else {
        console.error(text);
    }
    process.exitCode = 1;
});
