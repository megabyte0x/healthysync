import DodoPayments from 'dodopayments';
import { assert } from './assert';
import { HttpError, now, record, timestamp, wireTimestamp, type Row } from './store';

export type PlanSlug = 'hosted_monthly' | 'hosted_yearly';
export type BillingEnforcementMode = 'disabled' | 'enforce';
export type BillingStatus =
    | 'unpaid'
    | 'grace'
    | 'active'
    | 'past_due'
    | 'on_hold'
    | 'paused'
    | 'cancelled'
    | 'expired';

export type BillingEnv = {
    DODO_LICENSE_CHECKOUT_ENABLED?: string;
    DODO_PAYMENTS_API_KEY?: string;
    DODO_PAYMENTS_WEBHOOK_KEY?: string;
    DODO_PAYMENTS_ENVIRONMENT?: string;
    DODO_PRODUCT_ID_MONTHLY?: string;
    DODO_PRODUCT_ID_YEARLY?: string;
    BILLING_ENFORCEMENT_MODE?: string;
    BILLING_GRACE_DAYS?: string;
    BILLING_LAUNCH_AT?: string;
    BILLING_ALLOWED_RETURN_URLS?: string;
    // Test-only fetch hook so Miniflare tests exercise the real Dodo SDK without external I/O.
    __DODO_FETCH?: typeof fetch;
};

export type DodoSubscriptionRow = {
    billing_id: string;
    billing_status: BillingStatus;
    plan_slug: PlanSlug | null;
    dodo_customer_id: string | null;
    dodo_subscription_id: string | null;
    dodo_product_id: string | null;
    grace_ends_at: string | null;
    current_period_end: string | null;
    cancel_at_period_end: number;
    updated_at: string;
};

export type EntitlementDecision = {
    workspace_id: string;
    enforcement_mode: BillingEnforcementMode;
    access_allowed: boolean;
    billing_status: BillingStatus;
    billing_provider: 'dodo' | 'apple' | 'none';
    plan_slug: PlanSlug | null;
    grace_ends_at: string | null;
    current_period_end: string | null;
    cancel_at_period_end: boolean;
    has_customer_portal: boolean;
    plans: typeof HOSTED_PLANS;
};

export const HOSTED_PLANS = [
    {
        slug: 'hosted_monthly' as const,
        name: 'Hosted Storage Monthly',
        price_cents: 500,
        currency: 'USD',
        interval: 'month' as const,
        display_price: '$5/month',
        apple_product_id: 'monthly',
    },
    {
        slug: 'hosted_yearly' as const,
        name: 'Hosted Storage Yearly',
        price_cents: 1500,
        currency: 'USD',
        interval: 'year' as const,
        display_price: '$15/year',
        apple_product_id: 'yearly_hosted_storage',
    },
] as const;

export const webhookMaxBytes = 1024 * 1024;
// Workspaces from before the launch keep access for this many days from the launch.
const defaultGraceDays = 14;
const maxGraceDays = 90;
const defaultAllowedReturnUrls = [
    'https://healthysync.app/billing',
    'https://healthysync.app/billing/',
    'https://healthysync.app/billing/success',
];
const subscriptionWebhookTypes = new Set([
    'subscription.active',
    'subscription.renewed',
    'subscription.updated',
    'subscription.plan_changed',
    'subscription.past_due',
    'subscription.on_hold',
    'subscription.paused',
    'subscription.unpaused',
    'subscription.cancelled',
    'subscription.failed',
    'subscription.expired',
]);

export function billingEnforcementMode(env: BillingEnv): BillingEnforcementMode {
    // Only the launch date tells current workspaces from new ones. Without a readable one,
    // enforcing would lock out every current workspace at once and give none of them notice.
    if (billingLaunchAt(env) === null) {
        return 'disabled';
    }
    return env.BILLING_ENFORCEMENT_MODE === 'enforce' ? 'enforce' : 'disabled';
}

export function dodoEnvironment(env: BillingEnv): 'live_mode' | 'test_mode' {
    return env.DODO_PAYMENTS_ENVIRONMENT === 'live_mode' ? 'live_mode' : 'test_mode';
}

export function billingGraceDays(env: BillingEnv): number {
    const raw = (env.BILLING_GRACE_DAYS ?? '').trim();
    if (!raw) {
        return defaultGraceDays;
    }
    const parsed = Number.parseInt(raw, 10);
    if (!Number.isFinite(parsed) || parsed < 1) {
        return defaultGraceDays;
    }
    return Math.min(maxGraceDays, parsed);
}

export function billingLaunchAt(env: BillingEnv): string | null {
    const raw = (env.BILLING_LAUNCH_AT ?? '').trim();
    if (!raw) {
        return null;
    }
    try {
        return timestamp(raw);
    } catch {
        return null;
    }
}

export function addDaysToTimestamp(isoTimestamp: string, days: number): string {
    assert(Number.isInteger(days) && days >= 0, 'Grace days must be a non-negative integer');
    const ms = Date.parse(isoTimestamp);
    assert(Number.isFinite(ms), 'Timestamp must parse');
    return timestamp(new Date(ms + days * 24 * 60 * 60 * 1000).toISOString());
}

export function isPlanSlug(value: unknown): value is PlanSlug {
    return value === 'hosted_monthly' || value === 'hosted_yearly';
}

export function productIdForPlan(env: BillingEnv, plan: PlanSlug): string {
    const productId = (
        plan === 'hosted_monthly' ? env.DODO_PRODUCT_ID_MONTHLY : env.DODO_PRODUCT_ID_YEARLY
    )?.trim();
    if (!productId) {
        throw new HttpError(503, 'Hosted billing plan is not configured');
    }
    return productId;
}

export function planSlugForProductId(
    env: BillingEnv,
    productId: string | null | undefined,
): PlanSlug | null {
    if (!productId) {
        return null;
    }
    const monthly = env.DODO_PRODUCT_ID_MONTHLY?.trim();
    const yearly = env.DODO_PRODUCT_ID_YEARLY?.trim();
    if (monthly && productId === monthly) {
        return 'hosted_monthly';
    }
    if (yearly && productId === yearly) {
        return 'hosted_yearly';
    }
    return null;
}

export function allowedReturnUrls(env: BillingEnv): string[] {
    const raw = (env.BILLING_ALLOWED_RETURN_URLS ?? '').trim();
    if (!raw) {
        return defaultAllowedReturnUrls;
    }
    const list = raw
        .split(',')
        .map((item) => item.trim())
        .filter((item) => item.length > 0);
    return list.length > 0 ? list : defaultAllowedReturnUrls;
}

export function validatedReturnUrl(env: BillingEnv, candidate: unknown): string {
    const allowed = allowedReturnUrls(env);
    if (candidate === undefined || candidate === null || candidate === '') {
        return allowed[0];
    }
    if (typeof candidate !== 'string') {
        throw new HttpError(400, 'Invalid return_url');
    }
    const trimmed = candidate.trim();
    if (!allowed.includes(trimmed)) {
        throw new HttpError(400, 'Unsupported return_url');
    }
    return trimmed;
}

export function createDodoClient(
    env: BillingEnv,
    options: { requireApiKey?: boolean; requireWebhookKey?: boolean } = {},
): DodoPayments {
    const environment = dodoEnvironment(env);
    const apiKey = (env.DODO_PAYMENTS_API_KEY ?? '').trim();
    const webhookKey = (env.DODO_PAYMENTS_WEBHOOK_KEY ?? '').trim();

    if (options.requireApiKey) {
        if (!apiKey) {
            throw new HttpError(503, 'Billing provider is not configured');
        }
        if (environment === 'live_mode' && apiKey.startsWith('dodo_test_')) {
            throw new HttpError(503, 'Billing configuration mismatch');
        }
        if (environment === 'test_mode' && apiKey.startsWith('dodo_live_')) {
            throw new HttpError(503, 'Billing configuration mismatch');
        }
    }
    if (options.requireWebhookKey && !webhookKey) {
        throw new HttpError(503, 'Billing webhook verification is not configured');
    }

    return new DodoPayments({
        bearerToken: apiKey || 'webhook-verify-only',
        webhookKey: webhookKey || undefined,
        environment,
        fetch: env.__DODO_FETCH,
        maxRetries: env.__DODO_FETCH ? 0 : 2,
    });
}

export function grandfatheredGraceEnd(
    workspaceCreatedAt: string,
    env: BillingEnv,
): string | null {
    const launchAt = billingLaunchAt(env);
    if (!launchAt) {
        return null;
    }
    if (workspaceCreatedAt < launchAt) {
        return addDaysToTimestamp(launchAt, billingGraceDays(env));
    }
    return null;
}

type EvaluatedRow = {
    status: BillingStatus;
    entitled: boolean;
    graceEndsAt: string | null;
};

function evaluateDodoRow(
    row: DodoSubscriptionRow,
    grandfatheredEnd: string | null,
    currentTime: string,
): EvaluatedRow {
    const cancelAtPeriodEnd = row.cancel_at_period_end === 1;
    const periodEnd = row.current_period_end;
    if (row.billing_status === 'active') {
        const ended = periodEnd !== null && currentTime >= periodEnd;
        return {
            status: ended ? 'expired' : 'active',
            entitled: !ended,
            graceEndsAt: row.grace_ends_at,
        };
    }
    if (row.billing_status === 'past_due') {
        return { status: 'past_due', entitled: true, graceEndsAt: row.grace_ends_at };
    }
    if (row.billing_status === 'cancelled') {
        const withinPaid = Boolean(cancelAtPeriodEnd && periodEnd && currentTime < periodEnd);
        return { status: 'cancelled', entitled: withinPaid, graceEndsAt: row.grace_ends_at };
    }
    if (row.billing_status === 'grace') {
        const deadline = row.grace_ends_at ?? grandfatheredEnd;
        const active = Boolean(deadline && currentTime < deadline);
        return { status: active ? 'grace' : 'expired', entitled: active, graceEndsAt: deadline };
    }
    const remainingGrace = row.grace_ends_at ?? grandfatheredEnd;
    if (remainingGrace && currentTime < remainingGrace) {
        return { status: 'grace', entitled: true, graceEndsAt: remainingGrace };
    }
    if (row.billing_status === 'unpaid' && remainingGrace) {
        return { status: 'expired', entitled: false, graceEndsAt: remainingGrace };
    }
    return { status: row.billing_status, entitled: false, graceEndsAt: remainingGrace };
}

function appleIsActive(appleExpiresAt: string | null, currentTime: string): boolean {
    if (!appleExpiresAt) {
        return false;
    }
    if (appleExpiresAt === 'lifetime') {
        return true;
    }
    const normalized = normalizeOptionalTimestamp(appleExpiresAt);
    return Boolean(normalized && normalized > currentTime);
}

export function evaluateEntitlement(
    workspaceId: string,
    workspaceCreatedAt: string,
    dodoRow: DodoSubscriptionRow | null,
    env: BillingEnv,
    appleExpiresAt: string | null = null,
    currentTime: string = now(),
): EntitlementDecision {
    const mode = billingEnforcementMode(env);
    const grandfatheredEnd = grandfatheredGraceEnd(workspaceCreatedAt, env);

    if (appleIsActive(appleExpiresAt, currentTime) &&
        (!dodoRow || evaluateDodoRow(dodoRow, grandfatheredEnd, currentTime).status !== 'active')) {
        const periodEnd = appleExpiresAt && appleExpiresAt !== 'lifetime'
            ? normalizeOptionalTimestamp(appleExpiresAt)
            : null;
        return {
            workspace_id: workspaceId,
            enforcement_mode: mode,
            access_allowed: true,
            billing_status: 'active',
            billing_provider: 'apple',
            plan_slug: dodoRow?.plan_slug ?? null,
            grace_ends_at: null,
            current_period_end: periodEnd ? wireTimestamp(periodEnd) : null,
            cancel_at_period_end: false,
            has_customer_portal: Boolean(dodoRow?.dodo_customer_id),
            plans: HOSTED_PLANS,
        };
    }

    let evaluated: EvaluatedRow;
    if (dodoRow) {
        evaluated = evaluateDodoRow(dodoRow, grandfatheredEnd, currentTime);
    } else if (grandfatheredEnd) {
        const inGrace = currentTime < grandfatheredEnd;
        evaluated = {
            status: inGrace ? 'grace' : 'expired',
            entitled: inGrace,
            graceEndsAt: grandfatheredEnd,
        };
    } else {
        evaluated = { status: 'unpaid', entitled: mode === 'disabled', graceEndsAt: null };
    }

    return {
        workspace_id: workspaceId,
        enforcement_mode: mode,
        access_allowed: mode === 'disabled' ? true : evaluated.entitled,
        billing_status: evaluated.status,
        billing_provider: dodoRow?.dodo_subscription_id ? 'dodo' : 'none',
        plan_slug: dodoRow?.plan_slug ?? null,
        grace_ends_at: evaluated.graceEndsAt ? wireTimestamp(evaluated.graceEndsAt) : null,
        current_period_end: dodoRow?.current_period_end
            ? wireTimestamp(dodoRow.current_period_end)
            : null,
        cancel_at_period_end: dodoRow?.cancel_at_period_end === 1,
        has_customer_portal: Boolean(dodoRow?.dodo_customer_id),
        plans: HOSTED_PLANS,
    };
}

export function isSubscriptionWebhookType(type: string): boolean {
    return subscriptionWebhookTypes.has(type);
}

export function mapDodoSubscriptionStatus(
    dodoStatus: unknown,
    eventType: string,
): BillingStatus {
    if (typeof dodoStatus === 'string') {
        switch (dodoStatus) {
            case 'active':
                return 'active';
            case 'past_due':
                return 'past_due';
            case 'on_hold':
                return 'on_hold';
            case 'paused':
                return 'paused';
            case 'cancelled':
                return 'cancelled';
            case 'expired':
            case 'failed':
                return 'expired';
            case 'pending':
                return 'unpaid';
        }
    }
    switch (eventType) {
        case 'subscription.active':
        case 'subscription.renewed':
        case 'subscription.unpaused':
            return 'active';
        case 'subscription.past_due':
            return 'past_due';
        case 'subscription.on_hold':
            return 'on_hold';
        case 'subscription.paused':
            return 'paused';
        case 'subscription.cancelled':
            return 'cancelled';
        case 'subscription.expired':
        case 'subscription.failed':
            return 'expired';
        default:
            return 'unpaid';
    }
}

export function normalizeOptionalTimestamp(value: unknown): string | null {
    if (typeof value !== 'string' || !value.trim()) {
        return null;
    }
    try {
        return timestamp(value.trim());
    } catch {
        const parsed = Date.parse(value.trim());
        if (!Number.isFinite(parsed)) {
            return null;
        }
        return timestamp(new Date(parsed).toISOString());
    }
}

function nonEmptyString(value: unknown): string | null {
    return typeof value === 'string' && value.trim() ? value.trim() : null;
}

export function extractWebhookSubscriptionFields(
    eventType: string,
    data: Row,
    env: BillingEnv,
) {
    const subscriptionId = nonEmptyString(data.subscription_id);
    const customer = record(data.customer) ? data.customer : null;
    const customerId = nonEmptyString(customer?.customer_id) ?? nonEmptyString(data.customer_id);
    const productId = nonEmptyString(data.product_id);
    const metadata = record(data.metadata) ? data.metadata : null;
    const metadataBillingId = nonEmptyString(metadata?.billing_id)
        ?? nonEmptyString(metadata?.workspace_id);
    const metadataPlan = metadata && isPlanSlug(metadata.plan_slug) ? metadata.plan_slug : null;
    const planSlug = planSlugForProductId(env, productId) ?? metadataPlan;
    const billingStatus = mapDodoSubscriptionStatus(data.status, eventType);
    const currentPeriodEnd = normalizeOptionalTimestamp(data.next_billing_date);
    const cancelAtPeriodEnd = data.cancel_at_next_billing_date === true ? 1 : 0;

    return {
        subscriptionId,
        customerId,
        productId,
        metadataBillingId,
        planSlug,
        billingStatus,
        currentPeriodEnd,
        cancelAtPeriodEnd,
    };
}

export function mapCheckoutPaymentStatus(
    paymentStatus: unknown,
): 'created' | 'succeeded' | 'failed' | 'expired' {
    if (typeof paymentStatus !== 'string') {
        return 'created';
    }
    switch (paymentStatus) {
        case 'succeeded':
        case 'active':
            return 'succeeded';
        case 'failed':
        case 'cancelled':
            return 'failed';
        case 'expired':
            return 'expired';
        default:
            return 'created';
    }
}
