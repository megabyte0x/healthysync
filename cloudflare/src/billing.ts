import type { entitlement } from './apple-billing';
import type { DodoSubscriptionRow } from './dodo';
import { workspacesPerSubscription } from './release';
import { HttpError, now, type Row } from './store';

type Entitlement = ReturnType<typeof entitlement>;
type LicenseClaim = { billing_id: string; instance_id: string; subscription_id: string };

export class Billing {
    constructor(private db: D1Database) {}

    async expiry(id: string, allowSandbox = false) {
        const row = await this.db.prepare(
            "SELECT COALESCE(expires_at,'lifetime') AS plus_expires_at FROM entitlements " +
            'WHERE workspace_id=? AND revoked_at IS NULL ' +
            "AND (environment='Production' OR (?=1 AND environment='Sandbox')) " +
            "AND (expires_at IS NULL OR julianday(expires_at)>julianday('now')) " +
            "ORDER BY (environment='Production') DESC, (expires_at IS NULL) DESC, " +
            'julianday(expires_at) DESC LIMIT 1',
        ).bind(id, allowSandbox ? 1 : 0).first<string | null>('plus_expires_at');
        return row;
    }

    async entitle(id: string, e: Entitlement) {
        if (e.revoked_at !== null) {
            throw new HttpError(403, 'This purchase has been revoked');
        }
        const [, check] = await this.db.batch([
            this.db.prepare(
                'INSERT INTO entitlements(original_transaction_id,workspace_id,product_id,' +
                'environment,expires_at,revoked_at,signed_at,updated_at) SELECT ?,?,?,?,?,?,?,? ' +
                'WHERE (SELECT count(*) FROM entitlements WHERE original_transaction_id=? ' +
                'AND environment=? AND workspace_id<>?)<? ' +
                'AND NOT EXISTS (SELECT 1 FROM entitlements WHERE original_transaction_id=? ' +
                'AND environment=? AND workspace_id<>? AND revoked_at IS NOT NULL ' +
                'AND (expires_at IS NULL OR ? IS NULL OR expires_at>=?)) ' +
                'ON CONFLICT(original_transaction_id,workspace_id) DO ' +
                'UPDATE SET product_id=excluded.product_id,environment=excluded.environment,' +
                'expires_at=excluded.expires_at,revoked_at=excluded.revoked_at,' +
                'signed_at=excluded.signed_at,updated_at=excluded.updated_at ' +
                'WHERE excluded.environment=entitlements.environment ' +
                'AND excluded.signed_at>=entitlements.signed_at ' +
                'AND (entitlements.expires_at IS NOT NULL ' +
                'AND (excluded.expires_at IS NULL ' +
                'OR excluded.expires_at>=entitlements.expires_at))',
            ).bind(e.original_transaction_id, id, e.product_id, e.environment, e.expires_at,
                e.revoked_at, e.signed_at, now(), e.original_transaction_id, e.environment, id,
                workspacesPerSubscription, e.original_transaction_id, e.environment, id,
                e.expires_at, e.expires_at),
            this.db.prepare(
                'SELECT 1 FROM entitlements WHERE original_transaction_id=? AND workspace_id=? ' +
                'AND environment=?',
            ).bind(e.original_transaction_id, id, e.environment),
        ]);
        if (!check.results.length) {
            throw new HttpError(403,
                'This subscription cannot be attached to this workspace');
        }
    }

    async renew(e: Entitlement) {
        if (e.revoked_at !== null) {
            // A refund of an earlier term must not revoke a newer renewed term.
            await this.db.prepare(
                'UPDATE entitlements SET revoked_at=?,signed_at=?,updated_at=? ' +
                'WHERE original_transaction_id=? AND environment=? ' +
                'AND (? IS NULL OR (expires_at IS NOT NULL AND ?>=expires_at))',
            ).bind(
                e.revoked_at, e.signed_at, now(), e.original_transaction_id, e.environment,
                e.expires_at, e.expires_at,
            ).run();
            return;
        }
        await this.db.prepare(
            'UPDATE entitlements SET product_id=?,environment=?,expires_at=?,revoked_at=?,' +
            'signed_at=?,updated_at=? WHERE original_transaction_id=? AND environment=? ' +
            'AND signed_at<=?',
        ).bind(
            e.product_id, e.environment, e.expires_at, e.revoked_at, e.signed_at, now(),
            e.original_transaction_id, e.environment, e.signed_at,
        ).run();
    }

    async dodoSubscription(billingId: string): Promise<DodoSubscriptionRow | null> {
        const row = await this.db.prepare(
            'SELECT billing_id,billing_status,plan_slug,dodo_customer_id,' +
            'dodo_subscription_id,dodo_product_id,grace_ends_at,current_period_end,' +
            'cancel_at_period_end,updated_at FROM dodo_subscriptions WHERE billing_id=?',
        ).bind(billingId).first<DodoSubscriptionRow>();
        return row ?? null;
    }

    async initUnpaidDodo(billingId: string, at: string) {
        await this.db.prepare(
            'INSERT INTO dodo_subscriptions ' +
            '(billing_id,billing_status,plan_slug,dodo_customer_id,dodo_subscription_id,' +
            'dodo_product_id,grace_ends_at,current_period_end,cancel_at_period_end,updated_at) ' +
            "VALUES (?,'unpaid',NULL,NULL,NULL,NULL,NULL,NULL,0,?) " +
            'ON CONFLICT(billing_id) DO NOTHING',
        ).bind(billingId, at).run();
    }

    async initGraceDodo(billingId: string, graceEndsAt: string, at: string) {
        await this.db.prepare(
            'INSERT INTO dodo_subscriptions ' +
            '(billing_id,billing_status,plan_slug,dodo_customer_id,dodo_subscription_id,' +
            'dodo_product_id,grace_ends_at,current_period_end,cancel_at_period_end,updated_at) ' +
            "VALUES (?,'grace',NULL,NULL,NULL,NULL,?,NULL,0,?) " +
            'ON CONFLICT(billing_id) DO NOTHING',
        ).bind(billingId, graceEndsAt, at).run();
    }

    async saveCheckoutSession(session: {
        session_id: string;
        billing_id: string;
        plan_slug: string;
        product_id: string;
        status: string;
        created_at: string;
        updated_at: string;
    }) {
        await this.db.prepare(
            'INSERT INTO dodo_checkout_sessions ' +
            '(session_id,billing_id,plan_slug,product_id,status,created_at,updated_at) ' +
            'VALUES (?,?,?,?,?,?,?) ON CONFLICT(session_id) DO UPDATE SET ' +
            'status=excluded.status,updated_at=excluded.updated_at',
        ).bind(
            session.session_id,
            session.billing_id,
            session.plan_slug,
            session.product_id,
            session.status,
            session.created_at,
            session.updated_at,
        ).run();
    }

    async checkoutSession(billingId: string, sessionId: string): Promise<Row | null> {
        const row = await this.db.prepare(
            'SELECT session_id,billing_id,plan_slug,product_id,status,created_at,updated_at ' +
            'FROM dodo_checkout_sessions WHERE session_id=? AND billing_id=?',
        ).bind(sessionId, billingId).first<Row>();
        return row ?? null;
    }

    async latestCheckoutSession(billingId: string): Promise<Row | null> {
        const row = await this.db.prepare(
            'SELECT session_id,billing_id,plan_slug,product_id,status,created_at,updated_at ' +
            'FROM dodo_checkout_sessions WHERE billing_id=? ORDER BY created_at DESC LIMIT 1',
        ).bind(billingId).first<Row>();
        return row ?? null;
    }

    async updateCheckoutSessionStatus(
        billingId: string,
        sessionId: string,
        status: string,
        updatedAt: string,
    ) {
        await this.db.prepare(
            'UPDATE dodo_checkout_sessions SET status=?,updated_at=? ' +
            'WHERE session_id=? AND billing_id=?',
        ).bind(status, updatedAt, sessionId, billingId).run();
    }

    async resolveWebhookBillingId(
        metadataId: string | null,
        subscriptionId: string | null,
    ): Promise<string | null> {
        if (subscriptionId) {
            const bySub = await this.db.prepare(
                'SELECT billing_id FROM dodo_subscriptions WHERE dodo_subscription_id=? ' +
                'UNION ALL SELECT billing_id FROM dodo_license_claims WHERE subscription_id=?',
            ).bind(subscriptionId, subscriptionId).first<{ billing_id: string }>();
            if (bySub) {
                return bySub.billing_id;
            }
        }
        if (metadataId) {
            const direct = await this.db.prepare(
                'SELECT id FROM billing_workspaces WHERE id=?',
            ).bind(metadataId).first<{ id: string }>();
            if (direct) {
                return direct.id;
            }
            const mapped = await this.db.prepare(
                'SELECT billing_id FROM workspace_billing WHERE workspace_id=?',
            ).bind(metadataId).first<{ billing_id: string }>();
            if (mapped) {
                return mapped.billing_id;
            }
        }
        return null;
    }

    async licenseClaim(keyHash: string) {
        return this.db.prepare(
            'SELECT billing_id,instance_id,subscription_id FROM dodo_license_claims ' +
            'WHERE key_hash=?',
        ).bind(keyHash).first<LicenseClaim>();
    }

    async claimLicense(keyHash: string, instanceId: string, r: DodoSubscriptionRow) {
        const [claim] = await this.db.batch([
            this.db.prepare(
                'INSERT OR IGNORE INTO dodo_license_claims ' +
                '(key_hash,instance_id,subscription_id,billing_id) SELECT ?,?,?,? ' +
                'WHERE NOT EXISTS (SELECT 1 FROM dodo_refunded_subscriptions ' +
                'WHERE subscription_id=?) ' +
                'AND NOT EXISTS (SELECT 1 FROM dodo_subscriptions WHERE ' +
                '(dodo_subscription_id=? AND billing_id<>?) OR ' +
                '(billing_id=? AND dodo_subscription_id<>? AND (' +
                "billing_status='past_due' OR (billing_status='active' AND " +
                '(current_period_end IS NULL OR current_period_end>?)) OR ' +
                "(billing_status='cancelled' AND cancel_at_period_end=1 AND " +
                'current_period_end>?))))',
            ).bind(keyHash, instanceId, r.dodo_subscription_id, r.billing_id,
                r.dodo_subscription_id, r.dodo_subscription_id, r.billing_id, r.billing_id,
                r.dodo_subscription_id, r.updated_at, r.updated_at),
            this.db.prepare(
                'INSERT INTO dodo_subscriptions ' +
                '(billing_id,billing_status,plan_slug,dodo_customer_id,dodo_subscription_id,' +
                'dodo_product_id,current_period_end,cancel_at_period_end,updated_at) ' +
                'SELECT ?,?,?,?,?,?,?,?,? FROM dodo_license_claims ' +
                'WHERE key_hash=? AND instance_id=? ' +
                'ON CONFLICT(billing_id) DO UPDATE SET ' +
                'billing_status=excluded.billing_status,plan_slug=excluded.plan_slug,' +
                'dodo_customer_id=excluded.dodo_customer_id,' +
                'dodo_subscription_id=excluded.dodo_subscription_id,' +
                'dodo_product_id=excluded.dodo_product_id,' +
                'current_period_end=excluded.current_period_end,' +
                'cancel_at_period_end=excluded.cancel_at_period_end,updated_at=excluded.updated_at',
            ).bind(r.billing_id, r.billing_status, r.plan_slug, r.dodo_customer_id,
                r.dodo_subscription_id, r.dodo_product_id, r.current_period_end,
                r.cancel_at_period_end, r.updated_at, keyHash, instanceId),
        ]);
        return claim.meta.changes === 1;
    }

    async hasDodoWebhook(webhookId: string) {
        return !!await this.db.prepare(
            'SELECT 1 FROM dodo_webhook_events WHERE webhook_id=?',
        ).bind(webhookId).first();
    }

    async applyDodoWebhookEvent(input: {
        webhookId: string;
        eventType: string;
        subscriptionId: string | null;
        billingId: string | null;
        dodoRow: DodoSubscriptionRow | null;
        receivedAt: string;
        refundedSubscriptionIds?: string[];
    }): Promise<{ duplicate: boolean }> {
        const statements: D1PreparedStatement[] = [
            this.db.prepare(
                'INSERT INTO dodo_webhook_events ' +
                '(webhook_id,event_type,subscription_id,billing_id,received_at) ' +
                'VALUES (?,?,?,?,?)',
            ).bind(
                input.webhookId,
                input.eventType,
                input.subscriptionId,
                input.billingId,
                input.receivedAt,
            ),
        ];
        for (const id of input.refundedSubscriptionIds ?? []) {
            statements.push(
                this.db.prepare(
                    'INSERT OR IGNORE INTO dodo_refunded_subscriptions VALUES (?)',
                ).bind(id),
                this.db.prepare(
                    "UPDATE dodo_subscriptions SET billing_status='expired'," +
                    'cancel_at_period_end=0,' +
                    'updated_at=? WHERE dodo_subscription_id=?',
                ).bind(input.receivedAt, id),
            );
        }
        if (input.dodoRow) {
            const r = input.dodoRow;
            statements.push(this.db.prepare(
                'INSERT INTO dodo_subscriptions ' +
                '(billing_id,billing_status,plan_slug,dodo_customer_id,dodo_subscription_id,' +
                'dodo_product_id,grace_ends_at,current_period_end,cancel_at_period_end,' +
                'updated_at) SELECT ?,?,?,?,?,?,?,?,?,? WHERE NOT EXISTS ' +
                '(SELECT 1 FROM dodo_refunded_subscriptions WHERE subscription_id=?) ' +
                'AND NOT EXISTS (SELECT 1 FROM dodo_license_claims WHERE subscription_id=? ' +
                'AND billing_id<>?) ' +
                'ON CONFLICT(billing_id) DO UPDATE SET ' +
                'billing_status=excluded.billing_status,' +
                'plan_slug=COALESCE(excluded.plan_slug,dodo_subscriptions.plan_slug),' +
                'dodo_customer_id=COALESCE(' +
                'excluded.dodo_customer_id,dodo_subscriptions.dodo_customer_id),' +
                'dodo_subscription_id=COALESCE(' +
                'excluded.dodo_subscription_id,dodo_subscriptions.dodo_subscription_id),' +
                'dodo_product_id=COALESCE(' +
                'excluded.dodo_product_id,dodo_subscriptions.dodo_product_id),' +
                'grace_ends_at=COALESCE(' +
                'dodo_subscriptions.grace_ends_at,excluded.grace_ends_at),' +
                'current_period_end=COALESCE(' +
                'excluded.current_period_end,dodo_subscriptions.current_period_end),' +
                'cancel_at_period_end=excluded.cancel_at_period_end,' +
                'updated_at=excluded.updated_at ' +
                'WHERE (dodo_subscriptions.dodo_subscription_id IS NULL ' +
                'OR dodo_subscriptions.dodo_subscription_id=excluded.dodo_subscription_id ' +
                "OR excluded.billing_status IN ('active','past_due') " +
                "OR dodo_subscriptions.billing_status NOT IN ('active','past_due')) " +
                'AND (dodo_subscriptions.dodo_subscription_id IS excluded.dodo_subscription_id ' +
                'OR NOT EXISTS (SELECT 1 FROM dodo_license_claims WHERE subscription_id=?))',
            ).bind(
                r.billing_id,
                r.billing_status,
                r.plan_slug,
                r.dodo_customer_id,
                r.dodo_subscription_id,
                r.dodo_product_id,
                r.grace_ends_at,
                r.current_period_end,
                r.cancel_at_period_end,
                r.updated_at,
                r.dodo_subscription_id,
                r.dodo_subscription_id,
                r.billing_id,
                r.dodo_subscription_id,
            ));
        }
        try {
            await this.db.batch(statements);
            return { duplicate: false };
        } catch (error) {
            const message = error instanceof Error ? error.message : String(error);
            if (message.includes('UNIQUE constraint failed: dodo_webhook_events.webhook_id')) {
                return { duplicate: true };
            }
            throw error;
        }
    }
}
