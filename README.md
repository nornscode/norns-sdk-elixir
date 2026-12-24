# NornsSdk

[![CI](https://github.com/nornscode/norns-sdk-elixir/actions/workflows/ci.yml/badge.svg)](https://github.com/nornscode/norns-sdk-elixir/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Hex.pm](https://img.shields.io/hexpm/v/norns_sdk.svg)](https://hex.pm/packages/norns_sdk)

Elixir SDK for [Norns](https://github.com/nornscode/norns). Define agents and tools, connect as a worker, or send messages as a client.

## Install

```elixir
{:norns_sdk, "~> 0.4"}
```

## Quickstart

1. Start Norns locally (`docker compose up` in the Norns repo).
2. Set `NORNS_API_KEY` and `ANTHROPIC_API_KEY` in your environment.
3. Add the worker to your supervision tree.
4. Send messages with `NornsSdk.Client.send_message/4`.

## Worker

```elixir
defmodule MyTools.SearchDocs do
  use NornsSdk.Tool,
    name: "search_docs",
    description: "Search product documentation"

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{"query" => %{"type" => "string"}},
      "required" => ["query"]
    }
  end

  @impl true
  def execute(%{"query" => query}) do
    results = MyApp.Docs.search(query)
    {:ok, results}
  end
end

agent = NornsSdk.Agent.new(
  name: "support-bot",
  model: "claude-sonnet-5",
  system_prompt: "You are a customer support agent.",
  tools: [MyTools.SearchDocs],
  mode: :conversation
)

children = [
  {NornsSdk.Worker,
   url: "http://localhost:4000",
   api_key: System.get_env("NORNS_API_KEY"),
   llm_api_key: System.get_env("ANTHROPIC_API_KEY"),
   agent: agent}
]
```

The worker connects via WebSocket, registers the agent and tools, and handles LLM + tool tasks from the orchestrator. Reconnects automatically.

While a tool runs, `NornsSdk.current_caller/0` is who the run acts for, stamped by Norns from what it verified (the API key, the channel sender, the trigger, or the parent run): `%{"kind" => "person", "id" => "slack-acme:U123", "shared" => true, ...}`. Kinds are `person`, `agent`, `trigger` and `api`; `NornsSdk.acting_for/0` follows a sub-agent's run to its parent's caller. `NornsSdk.current_run_id/0` is the serving run, and `send_message/4` records it as the new run's origin.

### Agent options

```elixir
NornsSdk.Agent.new(
  name: "pls",
  purpose: "Personal assistant.",
  tools: [MyTools.GmailSearch, MyTools.WebSearch],
  allowed_tools: ["web_search"],        # offer only these tools (default: every tool)
  packs: ["coding"],                    # and every tool in these packs (use NornsSdk.Tool, pack: "coding")
  builtins: ["ask_human", "history_search"], # only these Norns built-ins (default: all)
  input_policy: :steer,                 # :queue (default), :steer or :interrupt
  role: :entry_point,                   # pin its role (default: worked out by the server)
  owners: ["person:slack-acme:U123"],
  caller_rules: [%{tools: ["gmail_*"], callers: ["owner", "trigger"], shared: false}]
)
```

With `input_policy: :steer`, a message that arrives while a reply is being worked on takes over: that run is marked `"superseded"` and a new run answers everything unanswered. `send_message(..., wait: true)` follows it to the run that took over; several sends can end on the same run, so post each run's answer once, keyed by `run_id`. `owners` and `caller_rules` keep tools away from the wrong callers: above, Gmail tools are for the owner (and schedules) only, never in a shared channel. Built-ins are `NornsSdk.Agent.builtins/0`; give an agent that talks to people other than its owner only what it needs, since `inspect_run` and the history tools read every run of the Agent.

## Client

```elixir
client = NornsSdk.Client.new("http://localhost:4000", api_key: "nrn_...")

# Fire and forget
{:ok, %{run_id: 42}} = NornsSdk.Client.send_message(client, "support-bot", "Hello!")

# Block until completion
{:ok, result} = NornsSdk.Client.send_message(client, "support-bot", "Hello!", wait: true)
IO.puts(result.output)

# With conversation key
{:ok, result} = NornsSdk.Client.send_message(client, "support-bot", "Follow up",
  conversation_key: "slack:U01ABC", wait: true)

# Inspect runs — reads return typed structs (access fields with dot syntax)
{:ok, run} = NornsSdk.Client.get_run(client, 42)
run.status   # "completed"
{:ok, events} = NornsSdk.Client.get_events(client, 42)

# Where it came from, and the input policy for this message only
NornsSdk.Client.send_message(client, "support-bot", "Hi", source: "web", input_policy: :queue)

# Outcomes: how a run turned out; the agent's history tools see them
NornsSdk.Client.record_outcome(client, 42, "performed", score: 4.5, key: "post-1")
{:ok, runs} = NornsSdk.Client.list_runs(client, outcome: "performed")
```

## The Agent: definition, pause, spend caps

On the server an app (`"pls"`) is an **Agent**, and each `NornsSdk.Agent` is one of its subagents. These calls take the Agent's slug.

```elixir
NornsSdk.Client.define(client, "pls", [manager, helper],
  channels: [%{name: "slack", connection: "acme-slack", subagent: "manager", match: %{"dm" => true}}])

NornsSdk.Client.pause(client, "pls")        # cancels runs under way, holds new messages
NornsSdk.Client.resume(client, "pls")       # delivers what was held
NornsSdk.Client.set_spend_caps(client, "pls", hourly_usd: 2, daily_usd: 20)  # nil removes a cap
NornsSdk.Client.spend(client, "pls")        # this hour's and today's spend against the caps
```

`define/4` pushes the whole definition as the Agent's next version and archives subagents an earlier push declared and this one leaves out. A worker does it on start with `definition: [agent: "pls", channels: ...]`. Over a spend cap, the run fails with `budget_exceeded` and the Agent pauses until the hour or day ends. Setting caps needs a key over every Agent.

### Agent records

The Agents themselves (create, archive, restore, definition history). Results are plain maps.

```elixir
{:ok, agent} = NornsSdk.Client.create_agent_record(client, "PLS", slug: "pls")
{:ok, agents} = NornsSdk.Client.list_agent_records(client, archived: true)
{:ok, _} = NornsSdk.Client.get_agent_record(client, "pls")
{:ok, %{"number" => _, "definition" => _}} = NornsSdk.Client.get_agent_definition(client, "pls")
{:ok, versions} = NornsSdk.Client.list_agent_versions(client, "pls")
:ok = NornsSdk.Client.delete_agent_record(client, "pls", force: true)  # 409 if a run is in progress without force
{:ok, %{"restored" => _, "skipped" => _}} = NornsSdk.Client.restore_agent_record(client, "pls")
```

### Subagents, runs and tools

```elixir
:ok = NornsSdk.Client.delete_subagent(client, 7, force: true)  # 409 with an active run without force
{:ok, _} = NornsSdk.Client.restore_subagent(client, 7)
{:ok, _} = NornsSdk.Client.get_subagent_status(client, 7)
{:ok, runs} = NornsSdk.Client.list_subagent_runs(client, 7)
{:ok, _} = NornsSdk.Client.get_run_summary(client, run_id)
{:ok, %{"run_id" => _}} = NornsSdk.Client.retry_run(client, run_id)
{:ok, %{"run_id" => _, "subagent_id" => _}} = NornsSdk.Client.fork_run(client, run_id, step: 2, message: "again")
{:ok, %{"data" => tools, "meta" => meta}} = NornsSdk.Client.list_tools(client)
{:ok, %{"data" => rows}} = NornsSdk.Client.tools_health(client, days: 30, subagent_id: 7)
```

### Grants and goals

```elixir
NornsSdk.Client.create_grant(client, "pls", "sales", "support")  # sales may ask pls at "support"
{:ok, goal} = NornsSdk.Client.create_goal(client, "pls", "growth", "Reach 1,000", "1,000 followers")
NornsSdk.Client.list_goal_entries(client, "pls", goal["id"], kind: "note", limit: 10)
NornsSdk.Client.decide_milestone(client, "pls", goal["id"], 5, true, note: "Looks good")
```

### Connectors and connections

```elixir
{:ok, connectors} = NornsSdk.Client.list_connectors(client)
{:ok, conn} = NornsSdk.Client.create_connection(client, "ops", "slack", secrets: %{"bot_token" => "xoxb-..."})
{:ok, _} = NornsSdk.Client.update_connection(client, conn["id"], enabled: false)
{:ok, _} = NornsSdk.Client.update_connection(client, conn["id"], agent: nil)  # any agent may use it; leave :agent out to keep it
{:ok, route} = NornsSdk.Client.create_connection_route(client, conn["id"], "support", match: %{"dm" => true}, conversation: "thread")
{:ok, messages} = NornsSdk.Client.list_connection_messages(client, conn["id"], limit: 20)
:ok = NornsSdk.Client.delete_connection_route(client, conn["id"], route["id"])
:ok = NornsSdk.Client.delete_connection(client, conn["id"])
```

### OAuth apps and credentials

```elixir
{:ok, app} = NornsSdk.Client.create_oauth_provider(client, preset: "github", client_id: "cid", client_secret: "s3cret")
{:ok, _} = NornsSdk.Client.update_oauth_provider(client, app["id"], userinfo_url: nil)  # null clears it; leave it out to keep it
{:ok, apps} = NornsSdk.Client.list_oauth_providers(client)
{:ok, grants} = NornsSdk.Client.list_oauth_grants(client)
:ok = NornsSdk.Client.delete_oauth_grant(client, hd(grants)["id"])
{:ok, cred} = NornsSdk.Client.create_credential(client, "stripe", hosts: ["api.stripe.com"], secret: "sk_live_...")
{:ok, _} = NornsSdk.Client.update_credential(client, cred["id"], secret: "sk_live_new")  # secrets are write-only: only secret_set comes back
{:ok, creds} = NornsSdk.Client.list_credentials(client)
{:ok, _} = NornsSdk.Client.get_credential(client, cred["id"])
:ok = NornsSdk.Client.delete_credential(client, cred["id"])
:ok = NornsSdk.Client.delete_oauth_provider(client, app["id"])
```

### Run webhooks

```elixir
{:ok, hook} = NornsSdk.Client.create_run_webhook(client, "https://example.com/hook", events: ["run.completed"])
hook["secret"]  # the signing secret appears in this response only: store it now
{:ok, _} = NornsSdk.Client.update_run_webhook(client, hook["id"], enabled: false)  # only the options given are sent
{:ok, %{"status" => "delivered"}} = NornsSdk.Client.test_run_webhook(client, hook["id"])  # "rejected" / "unreachable" come back as {:ok, result} too
{:ok, hooks} = NornsSdk.Client.list_run_webhooks(client)
{:ok, _} = NornsSdk.Client.get_run_webhook(client, hook["id"])
:ok = NornsSdk.Client.delete_run_webhook(client, hook["id"])

# Five-minute stand-ins for credentials an Agent's worker uses outside a run
{:ok, %{"stand_ins" => tokens}} = NornsSdk.Client.stand_ins(client, "support", ["stripe"], person: "alice")
```

### Run groups

```elixir
{:ok, group} = NornsSdk.Client.create_run_group(client, "support", name: "nightly", budget_usd: 5)
{:ok, _} = NornsSdk.Client.update_run_group(client, "support", group["id"], budget_usd: nil)  # nil removes the cap
{:ok, runs} = NornsSdk.Client.list_run_group_runs(client, "support", group["id"], status: "completed", limit: 50)  # default 100, max 500
{:ok, groups} = NornsSdk.Client.list_run_groups(client, "support", status: "open")
{:ok, _} = NornsSdk.Client.close_run_group(client, "support", group["id"])  # idempotent
{:ok, _} = NornsSdk.Client.cancel_run_group(client, "support", group["id"])  # idempotent
```

### Creator keys

```elixir
{:ok, key} = NornsSdk.Client.create_creator_key(client, "user-42")  # needs mints_creator_keys
key["token"]  # returned by create and rotate only: store it now
{:ok, keys} = NornsSdk.Client.list_creator_keys(client)  # no tokens
{:ok, key} = NornsSdk.Client.rotate_creator_key(client, "user-42")  # a new token; the key keeps its agents
{:ok, key} = NornsSdk.Client.get_creator_key(client, "user-42")  # with "spend_caps" and "spend" by window
{:ok, key} = NornsSdk.Client.update_creator_key(client, "user-42", daily_usd: 5, hourly_usd: nil)  # nil removes a cap
:ok = NornsSdk.Client.delete_creator_key(client, "user-42")  # a key this one did not make is {:error, {404, _}}
{:ok, key} = NornsSdk.Client.rotate_key(client, "ci")  # admin: a key over all agents only
```

### Triggers, events and hooks

```elixir
{:ok, trigger} = NornsSdk.Client.create_trigger(client, 7, "weekly", "Send the report", cron: "0 9 * * 5", timezone: "UTC")
{:ok, _} = NornsSdk.Client.update_trigger(client, trigger["id"], enabled: false)  # only the options given are sent
{:ok, _} = NornsSdk.Client.update_trigger(client, trigger["id"], post_to: nil)  # nil clears :cron, :event, :conversation_key, :fire_at and :post_to
{:ok, %{"run_id" => run_id}} = NornsSdk.Client.fire_trigger(client, trigger["id"])  # now, outside the schedule; {:error, {409, _}} when busy
{:ok, triggers} = NornsSdk.Client.list_triggers(client, subagent_id: 7)
:ok = NornsSdk.Client.delete_trigger(client, trigger["id"])

{:ok, %{"fired" => fired, "skipped" => skipped}} = NornsSdk.Client.send_event(client, "deploy.done", payload: %{"env" => "prod"})
{:ok, events} = NornsSdk.Client.list_events(client, event: "deploy.done", limit: 20)  # newest first, with deliveries

# An inbound webhook: POST to hook["path"] to start a run (that call is not part of this client)
{:ok, hook} = NornsSdk.Client.create_hook(client, 7, "github", signature_type: "github", signing_secret: "s3cret")
hook["token"]  # the server generates it
:ok = NornsSdk.Client.delete_hook(client, hook["id"])
```

### Sessions, keys and workers

```elixir
{:ok, sessions} = NornsSdk.Client.list_sessions(client, limit: 20, archived: false)
{:ok, session} = NornsSdk.Client.get_session(client, 12)  # with "messages" and "runs"
{:ok, _} = NornsSdk.Client.update_session(client, 12, title: "Refund question")  # title: nil clears it
:ok = NornsSdk.Client.delete_session(client, 12)  # archives; {:error, {409, _}} while a run is active, unless force: true
{:ok, _} = NornsSdk.Client.restore_session(client, 12)

# Key and worker admin needs a key over all agents, else {:error, {403, _}}
{:ok, key} = NornsSdk.Client.create_key(client, "ci", %{kind: "api", agents: "all"})
key["token"]  # in this response only: store it now
{:ok, _} = NornsSdk.Client.create_key(client, "gpu", %{kind: "worker", gard_id: 3, capabilities: ["llm", "tools"]})
{:ok, keys} = NornsSdk.Client.list_keys(client)  # never includes tokens
:ok = NornsSdk.Client.delete_key(client, "ci")  # by name
{:ok, workers} = NornsSdk.Client.list_workers(client)  # the connected ones

# Serverless workers: declared once, woken by Norns at wake_url. By numeric id.
{:ok, sw} = NornsSdk.Client.create_serverless_worker(client, "edge", "https://example.com/wake", capabilities: ["tools"])
sw["secret"]  # in this response only: store it now
{:ok, _} = NornsSdk.Client.update_serverless_worker(client, sw["id"], enabled: false)
{:ok, _} = NornsSdk.Client.list_serverless_workers(client)  # with "awake", never the secret
{:ok, _} = NornsSdk.Client.wake_serverless_worker(client, sw["id"])  # 202: queued, not yet up
:ok = NornsSdk.Client.delete_serverless_worker(client, sw["id"])
```

## Human-in-the-loop

An agent can call the built-in `ask_human` tool to pause and ask a question.
The run parks with status `"waiting"` until someone answers, and survives a
restart while parked.

```elixir
{:ok, result} = NornsSdk.Client.send_message(client, "support-bot", "Book me a table", wait: true)

if NornsSdk.MessageResult.waiting?(result) do
  IO.puts(result.waiting_for.question)   # "7pm or 8pm?"
  :ok = NornsSdk.Client.reply(client, result.run_id, "7pm")
end
```

`wait: true` returns as soon as the agent parks — it's waiting on you, so it
won't progress on its own. Sending the agent another message with
`send_message/4` answers the question too, which is usually what a chat or
Slack client wants; `reply/3` targets one specific run.

## Streaming

`stream/4` sends a message and forwards the run's events to a subscriber process
as they happen. This is the idiomatic Elixir shape — events arrive in your
mailbox, so it drops straight into a `GenServer` or `LiveView` `handle_info/2`.

```elixir
{:ok, _stream_pid} = NornsSdk.Client.stream(client, "support-bot", "Research quantum computing")

# Events arrive as {:norns_event, stream_pid, %NornsSdk.StreamEvent{}}.
# The terminal events are "completed", "error" and "superseded".
receive do
  {:norns_event, _pid, %NornsSdk.StreamEvent{type: "completed"} = ev} ->
    IO.puts(ev.data["output"])

  {:norns_event, _pid, %NornsSdk.StreamEvent{type: type, data: data}} ->
    IO.inspect({type, data}, label: "event")

  {:norns_closed, _pid, reason} ->
    # Socket closed before a terminal event (disconnect / timeout).
    IO.inspect(reason, label: "stream closed")
end
```

Pass `subscriber: pid` to deliver events to a process other than the caller.

## Docs

- [Release checklist](docs/release-v0.1-checklist.md)
- [Changelog](CHANGELOG.md)

## License

MIT
