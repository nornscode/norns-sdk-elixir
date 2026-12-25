# Changelog

All notable changes to `norns_sdk` are documented in this file.

## [0.7.0] - 2026-12-25

### Fixed
- The worker and `Client.stream/4` never connected: both failed on start with
  a bad return value. The worker now also reconnects after a disconnect.

### Added
- `Client.list_agent_records/2`, `create_agent_record/3`, `get_agent_record/2`,
  `delete_agent_record/3`, `restore_agent_record/2`, `get_agent_definition/2`
  and `list_agent_versions/2`: the `/api/v2/agents` records.
- `Client.list_grants/2`, `create_grant/5`, `revoke_grant/3`; `list_goals/3`,
  `create_goal/6`, `get_goal/3`, `update_goal/4`, `list_goal_entries/4` and
  `decide_milestone/6`.
- `Client.list_run_groups/3`, `create_run_group/3`, `get_run_group/3`,
  `update_run_group/4` (`nil` clears `name:` and `budget_usd:`),
  `list_run_group_runs/4`, `close_run_group/3` and `cancel_run_group/3`.
- `Client.create_creator_key/2` (the `token` is returned only here),
  `list_creator_keys/1`, `delete_creator_key/2` and `rotate_creator_key/2`:
  keys an app makes for its users (needs `mints_creator_keys`; a key it did
  not make is a 404); `rotate_key/2` replaces a key and returns a new token.
- `Client.get_creator_key/2` (a key with its spend and caps) and
  `update_creator_key/3` (`spend_caps` required; `nil` removes a cap).
- `Client.delete_subagent/3`, `restore_subagent/2`, `get_subagent_status/2`
  and `list_subagent_runs/2`; `get_run_summary/2`, `retry_run/2` and
  `fork_run/3`; `list_tools/1` and `tools_health/2` (these last three return
  the whole body, `meta` included).
- `Client.list_connectors/1`; `list_connections/1`, `create_connection/4`,
  `get_connection/2`, `update_connection/3` (`agent:` is sent whenever given,
  even as `nil`, which opens the connection to any agent) and
  `delete_connection/2`; `list_connection_messages/3`;
  `create_connection_route/4` and `delete_connection_route/3`.
- `Client.create_oauth_provider/2`, `list_oauth_providers/1`,
  `get_oauth_provider/2`, `update_oauth_provider/3` (`userinfo_url:` is sent
  whenever given, even as `nil`, which clears it) and `delete_oauth_provider/2`;
  `list_oauth_grants/1` and `delete_oauth_grant/2`; `create_credential/3`,
  `list_credentials/1`, `get_credential/2`, `update_credential/3` and
  `delete_credential/2`.
- `Client.create_run_webhook/3` (the signing `secret` is returned only here),
  `list_run_webhooks/1`, `get_run_webhook/2`, `update_run_webhook/3`,
  `delete_run_webhook/2` and `test_run_webhook/2` (a 502 is the test's result,
  returned as `{:ok, result}`); `stand_ins/4`: short-lived credential
  stand-ins for work outside a run.
- `Client.create_trigger/5`, `list_triggers/2`, `get_trigger/2`,
  `update_trigger/3` (`cron:`, `event:`, `conversation_key:`, `fire_at:` and
  `post_to:` are sent whenever given, even as `nil`, which clears them),
  `delete_trigger/2` and `fire_trigger/2` (the whole body, not under `data`; a
  busy agent is `{:error, {409, _}}`); `send_event/3` (the whole body);
  `create_hook/4` (the server generates the `token`), `list_hooks/1`,
  `get_hook/2`, `update_hook/3` (`message_path:` and `conversation_key_path:`
  are sent whenever given, even as `nil`) and `delete_hook/2`.
- `Client.list_events/2`: the latest events, newest first (`event:` and
  `limit:`).
- `Client.list_sessions/2` (`limit:`, `archived:`, `subagents:`),
  `get_session/2`, `update_session/3` (`title:` is sent whenever given, even as
  `nil`, which clears it), `delete_session/3` (archives; `force: true` past a
  409 for an active run) and `restore_session/2`; `create_key/3` (the `token`
  is in this response only), `list_keys/1`, `delete_key/2` (by name) and
  `list_workers/1`.
- `Client.create_serverless_worker/4` (the signing `secret` is returned only
  here), `list_serverless_workers/1`, `get_serverless_worker/2`,
  `update_serverless_worker/3`, `delete_serverless_worker/2` (all by the
  numeric `id`) and `wake_serverless_worker/2` (a 202 only means the wake was
  queued).

### Changed
- Internal: write goal-entries, decide-milestone and message request paths
  as single literals; no behaviour change.

## [0.6.0] - 2026-12-16

Needs a Norns with these features (norns PRs 118-127).

### Added
- `NornsSdk.Agent`: `purpose`, `role`, `family`, `allowed_tools`,
  `builtins`, `packs`, `owners`, `caller_rules`, `input_policy` and
  `debounce_ms`; `Agent.to_body/1` and `Agent.builtins/0`.
- `use NornsSdk.Tool, pack: "..."`: tool packs.
- `NornsSdk.current_run_id/0`, `current_caller/0` and `acting_for/0` inside a
  tool.
- `Client.define/4` pushes an Agent's whole definition, channels (and
  connection bindings) included; the worker's `definition:` option does it
  on start.
- `Client.pause/2`, `resume/2`, `spend/2` and `set_spend_caps/3`.
- `Client.list_runs/2` (with `outcome:`), `record_outcome/4`,
  `list_outcomes/2` and `cancel_run/2`.
- `send_message/4`: `source:`, `origin_run_id:` (defaults to the serving
  run) and `input_policy:`.
- `RunResponse`: `superseded_by_run_id`, `origin_run_id`, `origin`, `caller`
  and `outcomes`. `Client.new/2` takes `req_options:`.

### Changed
- Runs can be `"superseded"`. `wait: true` follows a superseded run to the
  run that answers; `MessageResult.superseded?/1` is an interrupted run
  nothing will answer. Streams end on `"superseded"`.

## [0.4.0] - 2026-10-16

### Added
- The worker joins with `features: ["message_cache"]` and keeps the message
  list Norns last sent it per run (`NornsSdk.History`), so Norns can send
  later steps as `messages_delta` (the change) instead of the whole history.
  A delta on a base the worker no longer holds is answered with
  `message_cache_miss` and Norns resends in full. Older Norns ignores the
  feature and sends the full list as before.

## [0.3.1] - 2026-10-04

### Fixed
- `input_tokens` now counts cache reads and writes, as norns expects. ReqLLM
  passes Anthropic's count through unchanged, and it leaves the cache out, so
  workers under-reported input (by ~90% on well-cached prompts) and
  `compact_at` fired late. `Format.from_anthropic_response/1` had the same
  gap.

### Added
- LLM results carry `usage.cache_read_tokens` and `usage.cache_write_tokens`
  when the provider reports them, and `model`, the model that served the
  call. Norns keeps both on the call's event to price it (norns 2026-10-04).

## [0.3.0] - 2026-09-09

### Added
- Compaction (norns 2026-09-09). The worker serves `purpose: "compact"`
  tasks: `NornsSdk.Format.compose_compaction_prompt/1` and
  `compaction_messages/1` build the summarisation call from the def's
  prompt, the earlier summary, and the folded history; the summary goes back
  as content. `NornsSdk.Agent` gains `context_policy`
  (`%{compact_at: tokens, keep: messages}`), registered in `model_config`.

### Changed
- `Format.messages_for_task/1` replaces the unconditional elision: tool
  results are elided only when the envelope carries no `context_policy`.

## [0.2.0] - 2026-09-09

### Added
- Worker-side rendering for the opaque-content protocol (norns "Content is
  opaque", 2026-09-09). `NornsSdk.Format.compose_system_prompt/1` builds the
  prompt from the def's prompt plus the `summary` and `date` in the task
  envelope; `render_message/1` turns kinded messages (`timer_completed`,
  `tool_denied`, `subagent_*`, `list_agents`, `inherited_context`) into the
  text the model used to see; `elide_old_tool_results/1` caps results older
  than the last two turns; `final_output/2` keeps the last substantive text
  when the final turn is empty. The worker reports `final_output` on every
  LLM result.
- Human-in-the-loop support. `NornsSdk.WaitingFor` carries the question a run is
  parked on; `RunResponse` and `MessageResult` gain a `waiting_for` field and a
  `waiting?/1` helper.
- `NornsSdk.Client.reply/3` — answer a run parked on an `ask_human` question.
  Sending the agent a normal message does the same thing; `reply/3` is for
  answering one specific run.

### Fixed
- `send_message/4` with `wait: true` now stops on the `"waiting"` run status
  instead of polling until timeout. A parked agent is waiting on the caller, so
  it returns with the question rather than hanging.

## [0.1.0] - 2026-07-20

### Added
- Initial Elixir SDK structure (`NornsSdk.Agent`, `NornsSdk.Tool`, `NornsSdk.Worker`, `NornsSdk.Client`)
- Provider-neutral wire format handling via `NornsSdk.Format`
- Multi-provider LLM support via ReqLLM (Anthropic, OpenAI, Google, Mistral, and more)
- Automatic provider inference from model name (e.g. `"claude-sonnet-4-20250514"` → Anthropic)
- Typed response structs for all client reads: `NornsSdk.RunResponse`,
  `NornsSdk.EventResponse`, `NornsSdk.AgentResponse`, `NornsSdk.ConversationResponse`,
  `NornsSdk.MessageResult`, and `NornsSdk.StreamEvent`, each with a `from_map/1`
  constructor. Read functions return these structs — access fields with dot syntax
  (e.g. `run.status`, `agent.id`).
- `NornsSdk.Client.stream/4` — streams a run's events to a subscriber process via
  `NornsSdk.StreamClient` (delivers `{:norns_event, pid, %StreamEvent{}}` messages,
  plus `{:norns_closed, pid, reason}` if the socket closes before a terminal event).
- CI pipeline (test, credo, security)
- Integration tests against live Norns server
- Release checklist docs
- README badges and usage examples

### Notes
- This is an early v0.1 release focused on core worker/client flows.
- API contracts will continue to harden alongside Norns runtime releases.
