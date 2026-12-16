defmodule NornsSdk.Agent do
  @moduledoc """
  Declarative agent definition.

  ## Usage

      agent = NornsSdk.Agent.new(
        name: "support-bot",
        model: "claude-sonnet-5",
        system_prompt: "You are a customer support agent.",
        tools: [MyTools.SearchDocs, MyTools.SendEmail],
        mode: :conversation,
        on_failure: :retry_last_step
      )
  """

  @enforce_keys [:name]
  defstruct [
    :name,
    model: "claude-sonnet-5",
    system_prompt: "",
    tools: [],
    mode: :task,
    checkpoint_policy: :on_tool_call,
    context_strategy: :sliding_window,
    context_window: 20,
    max_steps: 50,
    on_failure: :retry_last_step,
    # %{compact_at: input_tokens, keep: messages}: fold older history into a
    # summary once a response reports compact_at tokens. Pair it with
    # context_strategy: :none; the summarisation is served by this worker.
    context_policy: nil,
    # One line on what it is for, shown on the dashboard and to list_agents.
    purpose: nil,
    # Its place in the Agent's graph, pinned: :entry_point or :subagent. nil
    # leaves it to the server, which works it out from launches and channels.
    role: nil,
    # Subagents built from one pattern share a family; the dashboard folds them.
    family: nil,
    # Tool names this agent is offered. nil offers every tool in the tenant.
    allowed_tools: nil,
    # Norns built-ins this agent is offered (see builtins/0). nil offers
    # every one; [] none. The server refuses a call to one left out.
    builtins: nil,
    # Tool packs whose tools this agent is offered, alongside allowed_tools.
    packs: nil,
    # Who counts as the owner for caller_rules: "<kind>:<id>" strings.
    owners: nil,
    # [%{tools: [...], callers: [...], shared: false}]: who may use which
    # tools. Callers are "owner", a kind ("person", "agent", "trigger",
    # "api") or "<kind>:<id>". shared: false keeps the tools out of shared
    # channels.
    caller_rules: nil,
    # :queue (server default), :steer or :interrupt: what a message does
    # while this agent's conversation is already working.
    input_policy: nil,
    # Under steer or interrupt, how long a new run waits for more messages.
    debounce_ms: nil
  ]

  @builtins ~w(wait ask_human launch_agent list_agents inspect_run history_describe history_search history_query schedule list_schedules cancel_schedule)
  @roles [:entry_point, :subagent]
  @input_policies [:queue, :steer, :interrupt]

  @type t :: %__MODULE__{
          name: String.t(),
          model: String.t(),
          system_prompt: String.t(),
          tools: [module()],
          mode: :task | :conversation,
          checkpoint_policy: :every_step | :on_tool_call | :manual,
          context_strategy: :sliding_window | :none,
          context_window: pos_integer(),
          max_steps: pos_integer(),
          on_failure: :stop | :retry_last_step,
          context_policy: nil | %{compact_at: pos_integer(), keep: pos_integer()},
          purpose: String.t() | nil,
          role: :entry_point | :subagent | nil,
          family: String.t() | nil,
          allowed_tools: [String.t()] | nil,
          builtins: [String.t()] | nil,
          packs: [String.t()] | nil,
          owners: [String.t()] | nil,
          caller_rules: [map()] | nil,
          input_policy: :queue | :steer | :interrupt | nil,
          debounce_ms: non_neg_integer() | nil
        }

  @doc "The names of Norns' built-in tools, which `builtins` picks from."
  def builtins, do: @builtins

  def new(opts) when is_list(opts) do
    agent = struct!(__MODULE__, opts)

    if agent.role not in [nil | @roles] do
      raise ArgumentError, "Agent '#{agent.name}': role must be one of #{inspect(@roles)}"
    end

    if agent.input_policy not in [nil | @input_policies] do
      raise ArgumentError,
            "Agent '#{agent.name}': input_policy must be one of #{inspect(@input_policies)}"
    end

    case Enum.reject(agent.builtins || [], &(to_string(&1) in @builtins)) do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "Agent '#{agent.name}': builtins #{inspect(unknown)} are not Norns built-ins (#{Enum.join(@builtins, ", ")})"
    end

    agent
  end

  @doc """
  The agent as the REST API and an Agent definition take it (a subagent, in
  the server's words). Policies go only when set: an update replaces
  `model_config` whole, so dropping one here drops it on the server too.
  """
  def to_body(%__MODULE__{} = agent) do
    %{
      "name" => agent.name,
      "system_prompt" => agent.system_prompt,
      "model" => agent.model,
      "max_steps" => agent.max_steps,
      "model_config" => model_config(agent)
    }
    |> put_set("purpose", agent.purpose)
    |> put_set("role", agent.role && Atom.to_string(agent.role))
    |> put_set("family", agent.family)
  end

  defp model_config(agent) do
    tools =
      %{}
      |> then(fn t ->
        if agent.allowed_tools != nil or agent.packs != nil do
          t
          |> Map.put("mode", "allowlist")
          |> Map.put("allowed_tools", agent.allowed_tools || [])
          |> put_set("packs", agent.packs)
        else
          t
        end
      end)
      |> put_set("builtins", agent.builtins && Enum.map(agent.builtins, &to_string/1))
      |> put_set("owners", agent.owners)
      |> put_set(
        "caller_rules",
        agent.caller_rules && Enum.map(agent.caller_rules, &caller_rule/1)
      )

    %{
      "mode" => to_string(agent.mode),
      "checkpoint_policy" => to_string(agent.checkpoint_policy),
      "context_strategy" => to_string(agent.context_strategy),
      "context_window" => agent.context_window,
      "on_failure" => to_string(agent.on_failure),
      "context_policy" => context_policy(agent)
    }
    |> put_set("input_policy", agent.input_policy && Atom.to_string(agent.input_policy))
    |> put_set("debounce_ms", agent.debounce_ms)
    |> then(fn c -> if tools == %{}, do: c, else: Map.put(c, "tools", tools) end)
  end

  defp caller_rule(rule) do
    Map.new(rule, fn {k, v} -> {to_string(k), v} end)
  end

  defp put_set(map, _key, nil), do: map
  defp put_set(map, key, value), do: Map.put(map, key, value)

  def to_registration(%__MODULE__{} = agent) do
    %{
      "name" => agent.name,
      "model" => agent.model,
      "system_prompt" => agent.system_prompt,
      "mode" => Atom.to_string(agent.mode),
      "checkpoint_policy" => Atom.to_string(agent.checkpoint_policy),
      "context_strategy" => Atom.to_string(agent.context_strategy),
      "context_window" => agent.context_window,
      "max_steps" => agent.max_steps,
      "on_failure" => Atom.to_string(agent.on_failure),
      "context_policy" => context_policy(agent),
      "tools" => Enum.map(agent.tools, fn mod -> mod.__tool_name__() end)
    }
  end

  @doc false
  def context_policy(%__MODULE__{context_policy: %{compact_at: at} = policy}),
    do: %{"compact_at" => at, "keep" => Map.get(policy, :keep, 20)}

  def context_policy(_agent), do: nil
end
