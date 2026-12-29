# Schema v2 mover Worker (MEG-152)

This branch is the only place the data movers live; `main` never carries them.

- `index.mjs` is a Workflow, `healthsync-v2-move`, that moves every workspace on a v1 shard to a
  v2 shard with the tested mover in `../scripts/v2-migration.mjs`, one durable step per workspace.
- It has no route and no workers.dev address. An instance starts only through Cloudflare's API
  (`POST /accounts/{account}/workflows/healthsync-v2-move/instances`) with
  `{"params": {"source": "SHARD_1", "target": "SHARD_V2_1", "budget": WRITES}}`, or
  `{"params": {"action": "abort", "workspace": ID}}` before a workspace flips.
- It stops before a workspace that could pass the write budget. Run it again in the same billing
  month with the budget that is left, or in the next one.
- Before a run, mark the source draining in the directory
  (`UPDATE shards SET draining=1 WHERE binding='SHARD_1'`); after it, check that no route still
  names the source, then follow `docs/operations/d1-v2-cutover.md`.
- Deploy it only for a planned move, from a named commit of this branch, through the manual
  Workers Build for `healthsync-mover`. Delete the Worker once the moves are done.

Tests: `npm --prefix cloudflare test` includes the mover and this Workflow.
