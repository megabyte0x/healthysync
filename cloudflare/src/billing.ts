import type { entitlement } from './apple-billing';
import { workspacesPerSubscription } from './release';
import { HttpError, now } from './store';

type Entitlement = ReturnType<typeof entitlement>;

export class Billing {
    constructor(private db: D1Database) {}

    async expiry(id: string) {
        const row = await this.db.prepare(
            "SELECT COALESCE(expires_at,'lifetime') AS plus_expires_at FROM entitlements " +
            'WHERE workspace_id=? AND revoked_at IS NULL ' +
            "AND environment IN ('Production','Sandbox') " +
            "AND (expires_at IS NULL OR julianday(expires_at)>julianday('now')) " +
            "ORDER BY (environment='Production') DESC, (expires_at IS NULL) DESC, " +
            'julianday(expires_at) DESC LIMIT 1',
        ).bind(id).first<string | null>('plus_expires_at');
        return row;
    }

    async entitle(id: string, e: Entitlement) {
        const [, check] = await this.db.batch([
            this.db.prepare(
                'INSERT INTO entitlements(original_transaction_id,workspace_id,product_id,' +
                'environment,expires_at,revoked_at,signed_at,updated_at) SELECT ?,?,?,?,?,?,?,? ' +
                'WHERE (SELECT count(*) FROM entitlements WHERE original_transaction_id=? ' +
                'AND workspace_id<>?)<? ON CONFLICT(original_transaction_id,workspace_id) DO ' +
                'UPDATE SET product_id=excluded.product_id,environment=excluded.environment,' +
                'expires_at=excluded.expires_at,revoked_at=excluded.revoked_at,' +
                'signed_at=excluded.signed_at,updated_at=excluded.updated_at ' +
                'WHERE excluded.signed_at>=entitlements.signed_at',
            ).bind(e.original_transaction_id, id, e.product_id, e.environment, e.expires_at,
                e.revoked_at, e.signed_at, now(), e.original_transaction_id, id,
                workspacesPerSubscription),
            this.db.prepare(
                'SELECT 1 FROM entitlements WHERE original_transaction_id=? AND workspace_id=?',
            ).bind(e.original_transaction_id, id),
        ]);
        if (!check.results.length) {
            throw new HttpError(403,
                'This subscription is already used on the maximum number of workspaces');
        }
    }

    async renew(e: Entitlement) {
        await this.db.prepare(
            'UPDATE entitlements SET product_id=?,environment=?,expires_at=?,revoked_at=?,' +
            'signed_at=?,updated_at=? WHERE original_transaction_id=? AND signed_at<=?',
        ).bind(e.product_id, e.environment, e.expires_at, e.revoked_at, e.signed_at, now(),
            e.original_transaction_id, e.signed_at).run();
    }
}
