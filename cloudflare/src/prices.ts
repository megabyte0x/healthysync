// Local web prices for HealthSync Plus.
//
// Dodo Payments applies purchasing power parity (PPP) and Adaptive Currency at checkout from
// the buyer's billing country. This module asks Dodo for the same calculation ahead of time, so
// the website can show a visitor the price they will see at checkout. Dodo stays the source of
// truth: the website never sends a price, and a failed lookup falls back to the USD list price.
import { assert } from './assert';
import { createDodoClient, HOSTED_PLANS, productIdForPlan, type BillingEnv } from './dodo';
import type { PlanSlug } from './dodo';
import type { CountryCode } from 'dodopayments/resources/misc';

export type LocalPrice = { currency: string; amount: number };
export type PlanPrice = {
    slug: PlanSlug;
    interval: 'month' | 'year';
    list_price_cents: number;
    list_currency: 'USD';
    local: LocalPrice | null;
};
export type PriceSheet = { country: string | null; plans: PlanPrice[] };

// One entry per country, so the cache can never hold more than every ISO country code.
const cacheEntriesMax = 300;
const cacheTtlMs = 60 * 60 * 1000;
// A failed lookup is cached briefly too, so a visitor cannot make every request call Dodo.
const failureTtlMs = 5 * 60 * 1000;
const cache = new Map<string, { expires: number; plans: PlanPrice[] }>();

export function visitorCountry(cf: unknown): string | null {
    if (typeof cf !== 'object' || cf === null) {
        return null;
    }
    const country = (cf as { country?: unknown }).country;
    if (typeof country !== 'string' || !/^[A-Z]{2}$/.test(country)) {
        return null;
    }
    // Cloudflare marks Tor exits as T1 and unknown locations as XX.
    if (country === 'T1' || country === 'XX') {
        return null;
    }
    return country;
}

function listPrices(): PlanPrice[] {
    return HOSTED_PLANS.map((plan) => ({
        slug: plan.slug,
        interval: plan.interval,
        list_price_cents: plan.price_cents,
        list_currency: 'USD' as const,
        local: null,
    }));
}

function cached(country: string, at: number): PlanPrice[] | null {
    const entry = cache.get(country);
    if (!entry || entry.expires <= at) {
        return null;
    }
    return entry.plans;
}

function remember(country: string, plans: PlanPrice[], at: number) {
    if (!cache.has(country) && cache.size >= cacheEntriesMax) {
        cache.clear();
    }
    const complete = plans.every((plan) => plan.local !== null);
    cache.set(country, { expires: at + (complete ? cacheTtlMs : failureTtlMs), plans });
    assert(cache.size <= cacheEntriesMax, 'The price cache stays bounded');
}

async function localPrice(
    client: ReturnType<typeof createDodoClient>,
    productId: string,
    country: string,
): Promise<LocalPrice | null> {
    try {
        const preview = await client.checkoutSessions.preview({
            product_cart: [{ product_id: productId, quantity: 1 }],
            billing_address: { country: country as CountryCode },
        });
        const amount = preview.current_breakup?.subtotal;
        if (typeof preview.currency !== 'string' || !Number.isSafeInteger(amount) ||
            amount <= 0) {
            return null;
        }
        // The subtotal is the PPP-adjusted price before tax, in the checkout currency.
        return { currency: preview.currency, amount };
    } catch {
        return null;
    }
}

export async function priceSheet(
    env: BillingEnv,
    cf: unknown,
    at: number = Date.now(),
): Promise<PriceSheet> {
    const country = visitorCountry(cf);
    if (!country || env.DODO_LICENSE_CHECKOUT_ENABLED !== 'true') {
        return { country, plans: listPrices() };
    }
    const hit = cached(country, at);
    if (hit) {
        return { country, plans: hit };
    }
    const client = createDodoClient(env, { requireApiKey: true });
    const plans = await Promise.all(listPrices().map(async (plan) => ({
        ...plan,
        local: await localPrice(client, productIdForPlan(env, plan.slug), country),
    })));
    remember(country, plans, at);
    return { country, plans };
}

export function clearPriceCache() {
    cache.clear();
}
