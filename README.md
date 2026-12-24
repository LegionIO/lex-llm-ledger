# lex-llm-ledger

LLM observability persistence for LegionIO. Consumes metering and audit messages from
AMQP queues, decrypts audit payloads, enforces retention policies, and writes official
`legion-data` LLM lifecycle records for usage reporting and compliance.

## Queues Consumed

| Queue | Exchange | Binding | Content |
|---|---|---|---|
| `llm.metering.write` | `llm.metering` (topic) | `metering.#` | Cleartext token/cost metrics |
| `llm.audit.prompts` | `llm.audit` (topic) | `audit.prompt.#` | Encrypted prompt+response pairs |
| `llm.audit.tools` | `llm.audit` (topic) | `audit.tool.#` | Encrypted tool call records |

## Official Tables

- `llm_conversations` - Conversation container and retention/classification metadata
- `llm_messages` - Model-visible user and assistant messages
- `llm_message_inference_requests` - Operation, correlation, request payload, and policy context
- `llm_message_inference_responses` - Provider, provider instance, model, dispatch path, visible response, and thinking payload
- `llm_message_inference_metrics` - Tokens, latency, cost, and finance allocation
- `llm_tool_calls` - Provider-requested tool call lineage
- `llm_tool_call_attempts` - Tool execution outcomes and timing
- `llm_route_attempts` - Provider routing attempts
- `llm_context_accounting_events` - Context accounting evidence
- `llm_skill_events` - Skill audit events
- `llm_escalation_events` - Escalation audit events
- `llm_registry_availability_records` - Provider/model availability events

Install Data 1.11.16 before this writer. Data supplies the skill event model from
migration 129. Ledger owns the registry availability table and loads its model
after its normal extension migrations through schema 12. The separate core
registry event table has a different contract.

Escalation delivery still requires an existing compatible `llm_escalation_events`
table. Neither the current Data migration chain nor Ledger creates it on a fresh
installation. Verify that table separately before enabling escalation deliveries.

Prompt, metering, and tool consumers write the lifecycle tables directly. Registry
events are stored in `llm_registry_availability_records`. The legacy prompt,
metering, and tool tables have been renamed with a `z_archive_` prefix.

If metering arrives first, the prompt audit fills in missing request and
response JSON, supplied thinking and the context message count. A replay
preserves the original payloads.

The response records the final dispatch path separately from the billing tier.
The inference metric counts cache reads and writes separately. Thinking tokens
are part of output. Cache and thinking counts are never added to the total.

Tool events are correlated by request, provider call ID and execution order.
A client handoff records a pending call. The handoff alone creates no server
execution attempt and has no result payload. This also applies to the exact
placeholder from older clients when there is no source, index or argument data.
The database serializes position assignment per response. If a producer omits
the index or a different call has occupied it, Ledger takes the first open position.
A tool can arrive before its prompt or metering event. Ledger fills the parent
link once it has an exact match. An ambiguous event stays unlinked. A clipped
tool result is stored with `truncated: true`, `preview`, `original_chars` and
`sha256`. The attempt's `result_ref` identifies the full result in this case.

## Event Spine Target

The existing tables are useful reporting projections, but the uplift target is end-to-end visibility for every LLM-related lifecycle event. Ledger should add a canonical `llm_events` stream/table and keep `metering_records`, `prompt_records`, and `tool_records` as specialized query views or companion tables.

Every event should share these correlation keys:

- `conversation_id`
- `request_id`
- `exchange_id`
- `message_id`
- `parent_message_id`
- `message_seq`
- `correlation_id`
- `trace_id`
- `span_id`
- `event_id`
- `event_seq`

Event types should cover at least:

- request received, normalized, classified, enriched, and context-assembled
- routing candidates built, candidates excluded, offering selected, failover attempted, escalation attempted
- provider request started, provider response received, provider error/timeout/cancel
- response normalized, streamed chunk emitted, final response returned
- MCP/tool call planned, started, completed, failed, denied, or timed out
- fleet request published, broker accepted/unroutable, worker accepted, worker rejected, fleet response received
- metering emitted, audit emitted, ledger write queued, ledger write succeeded/failed, retry/dead-letter outcome

This lets operators reconstruct a conversation without replaying prompt bodies. Example: conversation `123` had 32 messages, one failed, five executed on Anthropic direct, four locally, the rest on GPU fleet, with per-step response time, token totals, cost allocation, and failover history.

Ledger has three distinct outputs:

1. **Legal/evidence reconstruction** - immutable, correlated, retention-controlled event evidence sufficient to answer a legal or security request. This favors completeness, ordering, integrity, and capture-mode correctness.
2. **Operational analytics** - structured projections for high-level patterns, cost, latency, quality, routing behavior, fleet utilization, tool usage, and failure rates. This favors queryability and aggregation without requiring raw prompt bodies.
3. **Governed training/evaluation datasets** - policy-approved derived datasets for model improvement, team/org use-case tuning, eval generation, routing-quality analysis, and tool-use learning. This must be derived from ledger events through explicit consent, classification, redaction/de-identification, retention, and export controls.

Training/eval export is not automatic reuse of raw audit. A future dataset builder should select eligible events, apply redaction and capture-mode policy, preserve provenance back to `event_id`/`conversation_id`, and write a dataset manifest that records data classes, consent basis, source filters, transform versions, and approval state.

## Key Design Decisions

- **Consumer only** - never publishes to any exchange
- **Passive exchange references** - does not declare `llm.metering` or `llm.audit` (owned by legion-llm)
- **DecryptionUnavailable causes NACK** - messages requeue until the node has Vault credentials
- **PHI TTL cap** - records flagged `contains_phi` use the configured cap (30 days by default) regardless of retention label
- **Idempotent official writes** - duplicate request/response/message references resolve to existing official rows

## Routing Uplift Target

The 2026-04-25 `legion-llm` routing redesign moves routing to operation-aware model offerings. Ledger should persist the enriched metadata published by `legion-llm` without owning routing policy.

Target metering, prompt, and tool records should be able to store:

- selected offering identity: `offering_id`, `provider_family`, `instance_id`, `canonical_model`, `provider_model`, `operation`, `transport`, `region`, `endpoint_hash`
- routing details: requested route, selected route, excluded candidates, lateral failover chain, vertical escalation chain, and policy decisions
- identity details: caller principal/canonical name/kind/source, accepting runtime identity, executing runtime identity for fleet requests, fleet lane, fleet class, network boundary, placement policy, fleet correlation ID, hashed reply target, and credential lease/grant metadata
- token and cost allocation: conversation ID, input/output/total tokens, selected-offering cost, pricing tier, configured baseline/comparable provider cost, avoided cost, and aggregation keys for tier, fleet class, provider family, instance, model, transport, and lane
- compliance details: `contains_pii`, `contains_phi`, `contains_pci`, `data_classes`, `jurisdictions`, `retention_policy`, and `capture_mode`
- model provenance: management state, model depot registry ID, artifact digest, signature verification status, rollout ring, and approval state
- tool provenance: source type/server, policy tags, approval/denial state, redacted or hashed resource identifiers, and input/output classification flags
- registry/availability events: worker heartbeat, lane availability, offering availability, model sync state, degraded/draining/blocked transitions, and capacity changes from `llm.registry`

The uplift must validate the existing runners and migrations against this target. Current tables already capture core metering, prompt audit, and tool audit, but they need additional correlation fields, routing/offering fields, token context fields, cost allocation fields, identity/fleet fields, and event-spine coverage for request/response/MCP lifecycle events that are not prompt or tool records.

Audit capture modes expected from `legion-llm`:

- `none` - do not publish prompt/tool body audit
- `metadata_only` - store routing/classification/token/cost metadata only
- `redacted` - store redacted bodies plus redaction metadata
- `encrypted_raw` - store encrypted full payloads for approved consumers
- `raw` - plaintext full payloads for local/dev or explicitly approved environments

Prompt/tool audit should be durable. If transport is unavailable, `legion-llm` should rely on durable broker semantics or fail closed upstream when policy requires durable audit; ledger does not spool audit locally.

For async `:fleet` inference, ledger records should preserve the original caller identity and record both runtimes: the process that accepted/enqueued the request and the worker process that executed the provider call. Fleet records should also persist the selected lane, worker fleet class (`endpoint`, `datacenter`, `cloud_vpc`, etc.), placement policy, and model provenance so investigators can tell whether a request ran on the caller's own machine, another endpoint, a datacenter GPU, or a cloud-adjacent worker. The raw RabbitMQ `reply_to` queue should remain transport-only; persisted records should use a stable hash plus the `correlation_id` for reconstruction.

Fleet registry history should arrive through RabbitMQ rather than endpoint workers writing directly to the database. `legion-llm` and provider workers publish availability events to `llm.registry`; ledger consumes those events and persists durable history for operator diagnostics, audit, and legal reconstruction.

Ledger should be able to answer spend-allocation questions without replaying raw prompts: how many input/output tokens a conversation used, how tokens split across Anthropic direct versus fleet GPU versus endpoint MacBook fleet, and estimated dollars saved by local/fleet execution compared with a configured cloud/frontier baseline.

Ledger is not on the LLM execution critical path. If the database is unavailable, ledger consumers should retry or dead-letter through RabbitMQ transport policy while `legion-llm` continues routing and executing requests. Compliance profiles that require durable audit before response are the explicit exception and should fail closed upstream with a clear policy error.

## Requirements

- `legion-cache` >= 1.3.18 (native cache readiness)
- `legion-data` >= 1.11.16 (official LLM lifecycle schema)
- `legion-json` >= 1.2 (JSON serialization)
- `legion-logging` >= 1.3 (structured exception logging)
- `legion-settings` >= 1.3 (extension-scoped retention settings)
- `legion-transport` >= 1.4.14 (AMQP transport)
- `legion-crypt` >= 1.5 (for decrypting audit messages, optional at runtime)

## Configuration

Ledger runs with safe defaults and reads extension settings from
`extensions.llm.ledger`:

```json
{
  "extensions": {
    "llm": {
      "ledger": {
        "cache_ttl": {
          "identity": 3600,
          "conversations": 300,
          "messages": 120,
          "requests": 120,
          "responses": 120,
          "metrics": 120,
          "route_attempts": 120,
          "context_accounting_events": 60
        },
        "retention": {
          "default_days": 90,
          "phi_ttl_days": 30,
          "purge_batch_size": 25,
          "purge_max_batches": 100,
          "purge_max_children": 5000
        }
      }
    }
  }
}
```

Use `extensions.llm.ledger.cache_ttl` for the lifetime of new cache entries
in seconds. Set the values on Ledger itself. A partial override keeps the
other defaults. Changing a cache lifetime leaves the underlying conversation
expiry and retention policy intact. Direct cache readers register only their
cache defaults. The host supplies retention and reconciliation policy during
extension setup. Standalone writers need the complete retention settings.

`default_days` controls records with the `default` retention label. `phi_ttl_days`
caps PHI records even when the event asks for longer or permanent retention.

The hourly cleanup uses `purge_batch_size` (1–500) and `purge_max_batches`
(1–1,000) under `extensions.llm.ledger.retention`. It removes the oldest due
conversations first and rechecks `expires_at` on deletion. PostgreSQL skips
locked rows so a writer can finish. Rows still due after a lock conflict or
the batch limit remain eligible for the next run.

The reported count covers deleted conversations only. Foreign keys govern
related records. Data 1.11.14 adds indexes for these checks. The shared
conversation cache drops ID and UUID lookups after the transaction commits.

The configured `purge_max_children` value (default 5,000, range 1–25,000) bounds linked rows per batch.

### Bounded maintenance

The scheduled worker checks orphaned tool calls and metering messages on each run.
Set the positive values in `extensions.llm.ledger.reconciliation` to tune the cadence
(interval_seconds, default 120), page size (batch_size, default 200) and initial
age limit (lookback_seconds, default 300). Continuing pages use the same start time.

The normal host loads these defaults before starting the actor. If you call
the runners outside the host, initialize the Ledger models and the complete
reconciliation section first. An incomplete policy fails before the scan.
The actor runs both repairs and reports the first failure. When both succeed,
its linked count describes the metering pass alone.

If an oversized or contended graph uses up the retention window, the next
run continues after it. Reconciliation pages pending messages, orphaned
tools and their candidate requests separately. Each pass has an upper
ID bound so new rows cannot keep earlier deferred work waiting forever.
The next pass rechecks the queue, including late arrivals still inside
the reconciliation lookback.

The worker keeps its position in memory. A connected shared cache can
carry it across restarts. Losing that cache starts a new pass. Positions
contain only numeric boundaries. They never authorize deletion or linking.
Database errors leave the last completed position available for retry.

PostgreSQL can clear optional message or conversation references during a
response cascade. Cleanup checks all three references before detaching
them from locked tools. If a selected owner survives, the transaction
restores its tool links. A cross-owner message reference defers the graph.

### Retention ownership

Explicit conversation IDs keep their existing meaning. New deliveries
without one are grouped by the stable Ledger request reference. Prompt and
metering events therefore need the same request reference. A retry whose
request still exists keeps its recorded conversation.

The legacy shared fallback has no reliable per-request expiry history.
Retention defers it intact. The normal expiry policy and timer are unchanged.
The child budget includes requests, messages, compactions, responses, metrics,
routing attempts, context accounting, tool calls and their attempts. The
cleanup also accounts for affected audit references. Cross-owner references
and oversized graphs defer a candidate. Cache entries are retired only for
owners that were removed and only after commit. A late cache refill
requires a current parent lookup. Expired owner entries use Data again.

Encrypted audit messages must include an `iv` header; missing-IV messages are
rejected as malformed encrypted audit records rather than retried.

### Input roles

The linked input message records the last item of a captured request. A tool
return keeps its tool role even when the request includes an earlier user
question. Typed result blocks stay out of user previews. A legacy plain
prompt still produces a user message. An empty input has no user message.
The full request keeps its supplied structure. Repeating a delivery keeps
the original linked messages, including those written before this change.

### Looking up a metered execution

For paired HTTP events the request ID stays public on the event, its
message context and the existing request header. If the public IDs agree
and both exchange IDs carry the same server execution ID, Ledger uses that
execution to join the prompt, meter and tool attempts. Earlier publishers
can continue sending the execution as the context request ID. Publishing
the same event twice keeps one metric. A new execution gets its own metric.

Use the exact execution ID or a unique client ID of up to 128 characters
with `Legion::Extensions::Llm::Ledger::Runners::Metering.find(request_ref: value)`.
The existing `{ result: :not_found }` response covers ambiguous references.
Prefer an execution ID for a service parent. A client ID links a parent only
while the match is unique. Redelivery of a child can fill a missing parent
after that parent is recorded. A trace alone never creates a client alias.

## Usage

New Ruby callers and subscriptions use `insert`. The earlier in-process
`write_metering_record`, `write_prompt_record`, `write_tool_record`,
`write_skill_record`, `write_registry_availability_record` and
`write_escalation_record` methods also accept a decoded payload hash and
optional metadata as positional arguments. Transport owns decoding.
Escalation still requires the existing compatible table.

Each older Ruby writer accepts a nonempty decoded hash and an optional
metadata hash. Use `write_metering_record(body, metadata)` or
`write_metering_record(body, metadata: metadata)`. Each explicit keyword
overrides its corresponding positional value. The keyword-only `insert`
method accepts `payload:` and `metadata:` or a flat subscription record.

String and symbol keys are accepted. A nonempty explicit header map wins
as a whole. With no explicit headers, the writer uses inline `x-legion-*`
and `legion_protocol_version` fields. Supplied properties and other
metadata survive normalization. Encoded input belongs to Transport.

```ruby
# Metering write (called by Metering actor)
Legion::Extensions::Llm::Ledger::Runners::Metering.insert(payload: payload, metadata: metadata)

# Usage summary
Legion::Extensions::Llm::Ledger::Runners::UsageReporter.summary(period: 'day', group_by: 'provider_instance')

# Budget check
Legion::Extensions::Llm::Ledger::Runners::UsageReporter.budget_check(budget_id: 'budget_q1', budget_usd: 100.0)

# Provider health
Legion::Extensions::Llm::Ledger::Runners::ProviderStats.health_report

# One-time legacy reconciliation
Legion::Extensions::Llm::Ledger::Backfill::LegacyLlmRecords.run
```

## Development

```bash
bundle install
bundle exec rspec
bundle exec rubocop
```

## License

MIT
