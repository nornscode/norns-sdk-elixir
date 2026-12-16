defmodule NornsSdk do
  @moduledoc """
  Elixir SDK for the Norns durable agent runtime.

  Two main components:

  - `NornsSdk.Worker` — connects to Norns as a worker, registers agents/tools,
    handles LLM and tool tasks. Add to your supervision tree.
  - `NornsSdk.Client` — sends messages to agents, queries runs, manages conversations,
    and streams run events (`stream/4`). Used by web servers, bots, CLI tools.

  Client reads return typed structs (`NornsSdk.RunResponse`, `NornsSdk.AgentResponse`,
  `NornsSdk.EventResponse`, `NornsSdk.ConversationResponse`, `NornsSdk.MessageResult`,
  and `NornsSdk.StreamEvent`).
  """

  @doc "The run whose tool call is being served, or nil outside a tool."
  @spec current_run_id() :: integer() | nil
  def current_run_id, do: Process.get(:norns_run_id)

  @doc """
  Who the serving run acts for, or nil outside a tool.

  Stamped by Norns from what it verified (the API key, the channel sender,
  the trigger, or the parent run), never from a client field:
  `%{"kind" => "person" | "agent" | "trigger" | "api", "id" => ..., ...}`. A
  person from a channel also has `"name"`, `"connection"`, `"channel"` and
  `"shared"`. An `"agent"` caller (a sub-agent's run) carries `"for"`, the
  caller its parent acted for. Empty map on a Norns that predates callers.
  """
  @spec current_caller() :: map() | nil
  def current_caller, do: Process.get(:norns_caller)

  @doc "`current_caller/0`, or for a sub-agent's run, the caller its parent acted for."
  @spec acting_for() :: map() | nil
  def acting_for, do: acting_for(current_caller())

  @doc false
  def acting_for(%{"kind" => "agent", "for" => parent}) when is_map(parent), do: parent
  def acting_for(caller), do: caller
end
