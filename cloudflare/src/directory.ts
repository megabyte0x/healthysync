import { HttpError } from './store';

export const shardProvisionBytes = 8_000_000_000;

type Shard = { binding: string; writable: number; schema: 1 | 2; draining?: number };
type Route = Shard & { workspace_id: string; billing_id: string; state: string };

export class Directory {
    constructor(private db: D1Database, private bindings: Record<string, D1Database>) {}

    async active() {
        const state = await this.db.prepare('SELECT active FROM routing_state WHERE id=1')
            .first<number>('active');
        return state === 1;
    }

    async resolve(hash: string) {
        const route = await this.db.prepare(
            'SELECT w.workspace_id,w.binding,w.state,s.writable,s.schema,s.draining,b.billing_id ' +
            'FROM token_routes t ' +
            'JOIN workspace_routes w USING(workspace_id) JOIN shards s USING(binding) ' +
            'JOIN workspace_billing b USING(workspace_id) ' +
            'WHERE t.token_hash=?',
        ).bind(hash).first<Route>();
        if (!route) {
            throw new HttpError(403, 'Invalid bearer token');
        }
        if (route.state === 'moving') {
            throw new HttpError(503, 'Workspace migration in progress; retry later');
        }
        return route;
    }

    // Records a request on a shard whose workspaces are moving, so that a move can wait for it.
    async admitLegacyRequest(workspaceId: string, binding = 'DB') {
        const requestId = crypto.randomUUID();
        const result = await this.db.prepare(
            'INSERT INTO workspace_requests SELECT workspace_id,? FROM workspace_routes ' +
            "WHERE workspace_id=? AND binding=? AND state='active' " +
            'AND EXISTS(SELECT 1 FROM routing_state WHERE id=1 AND active=1)',
        ).bind(requestId, workspaceId, binding).run();
        if (result.meta.changes !== 1) {
            throw new HttpError(503, 'Workspace migration in progress; retry later');
        }
        return async () => {
            await this.db.prepare(
                'DELETE FROM workspace_requests WHERE workspace_id=? AND request_id=?',
            ).bind(workspaceId, requestId).run();
        };
    }

    async allocate(): Promise<Shard> {
        const { results } = await this.db.prepare(
            'SELECT binding,writable,schema FROM shards WHERE provision=1 ORDER BY binding',
        ).all<Shard>();
        const sizes = await Promise.allSettled(results.map(async shard => ({
            shard,
            bytes: (await this.database(shard.binding).prepare('SELECT 1 FROM workspaces LIMIT 1')
                .all()).meta.size_after,
        })));
        const available = sizes.flatMap(result => result.status === 'fulfilled' &&
            Number.isFinite(result.value.bytes) && result.value.bytes < shardProvisionBytes
            ? [result.value] : []);
        available.sort((left, right) => left.bytes - right.bytes);
        if (!available.length) {
            throw new HttpError(503, 'No hosted storage shard available; retry later');
        }
        return available[0].shard;
    }

    database(binding: string) {
        if (!Object.hasOwn(this.bindings, binding) || !this.bindings[binding]) {
            throw new HttpError(503, 'Hosted storage shard unavailable; retry later');
        }
        return this.bindings[binding];
    }

    async register(workspaceId: string, binding: string, hashes: string[], billingId?: string) {
        const subject = billingId ?? workspaceId;
        await this.db.batch([
            this.db.prepare('INSERT INTO workspace_routes(workspace_id,binding) VALUES (?,?)')
                .bind(workspaceId, binding),
            ...(billingId ? [] : [
                this.db.prepare('INSERT INTO billing_workspaces VALUES (?)').bind(subject),
            ]),
            this.db.prepare('INSERT INTO workspace_billing VALUES (?,?)')
                .bind(workspaceId, subject),
            ...hashes.map(hash => this.tokenStatement(workspaceId, hash)),
        ]);
    }

    async registerToken(workspaceId: string, hash: string) {
        await this.tokenStatement(workspaceId, hash).run();
    }

    async remove(workspaceId: string) {
        await this.db.prepare('DELETE FROM workspace_routes WHERE workspace_id=?')
            .bind(workspaceId).run();
    }

    private tokenStatement(workspaceId: string, hash: string) {
        return this.db.prepare('INSERT INTO token_routes VALUES (?,?)').bind(hash, workspaceId);
    }
}
