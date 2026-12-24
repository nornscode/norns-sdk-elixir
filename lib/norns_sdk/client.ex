defmodule NornsSdk.Client do
  @moduledoc """
  Client for interacting with Norns agents.

  Sends messages, queries runs, manages conversations.

  ## Usage

      client = NornsSdk.Client.new("http://localhost:4000", api_key: "nrn_...")

      # Fire and forget
      {:ok, %{run_id: 42}} = NornsSdk.Client.send_message(client, "support-bot", "Hello!")

      # Block until completion
      {:ok, result} = NornsSdk.Client.send_message(client, "support-bot", "Hello!", wait: true)
      result.output
  """

  alias NornsSdk.{AgentResponse, ConversationResponse, EventResponse, MessageResult, RunResponse}

  defstruct [:base_url, :api_key, req_options: []]

  @type t :: %__MODULE__{base_url: String.t(), api_key: String.t(), req_options: keyword()}

  @doc """
  A client. Options: `:api_key` (defaults to `NORNS_API_KEY`) and
  `:req_options`, extra options for every `Req` call (e.g. an `:adapter` in
  tests).
  """
  def new(url, opts \\ []) do
    %__MODULE__{
      base_url: String.trim_trailing(url, "/"),
      api_key: Keyword.get(opts, :api_key, System.get_env("NORNS_API_KEY") || ""),
      req_options: Keyword.get(opts, :req_options, [])
    }
  end

  # --- Agents ---

  def list_agents(%__MODULE__{} = client) do
    case get(client, "/api/v2/subagents") do
      {:ok, %{"data" => agents}} -> {:ok, Enum.map(agents, &AgentResponse.from_map/1)}
      error -> error
    end
  end

  def get_agent(%__MODULE__{} = client, id) when is_integer(id) do
    case get(client, "/api/v2/subagents/#{id}") do
      {:ok, %{"data" => agent}} -> {:ok, AgentResponse.from_map(agent)}
      error -> error
    end
  end

  def get_agent(%__MODULE__{} = client, name) when is_binary(name) do
    case list_agents(client) do
      {:ok, agents} ->
        case Enum.find(agents, &(&1.name == name)) do
          nil -> {:error, :not_found}
          agent -> {:ok, agent}
        end

      error ->
        error
    end
  end

  def create_agent(%__MODULE__{} = client, %NornsSdk.Agent{} = agent) do
    case post(client, "/api/v2/subagents", NornsSdk.Agent.to_body(agent)) do
      {:ok, %{"data" => a}} -> {:ok, AgentResponse.from_map(a)}
      error -> error
    end
  end

  def update_agent(%__MODULE__{} = client, id, %NornsSdk.Agent{} = agent) when is_integer(id) do
    case put(client, "/api/v2/subagents/#{id}", NornsSdk.Agent.to_body(agent)) do
      {:ok, %{"data" => a}} -> {:ok, AgentResponse.from_map(a)}
      error -> error
    end
  end

  def ensure_agent(%__MODULE__{} = client, %NornsSdk.Agent{} = agent) do
    case get_agent(client, agent.name) do
      {:ok, %AgentResponse{id: id}} ->
        update_agent(client, id, agent)

      {:error, :not_found} ->
        create_agent(client, agent)
    end
  end

  # --- The Agent (the app: its whole definition, pause, spend) ---

  @doc """
  Declare an Agent's subagents in one call, as its next version. `agent` is
  the Agent's slug (`"pls"`). Creates or updates each subagent and archives
  the ones an earlier push declared that this one leaves out.

  Options: `:channels`, the ways in, as `%{"web" => ["support-bot"]}` or a
  list of channel maps (one naming a `"connection"` binds that connection:
  `%{"name" => "slack", "connection" => "acme-slack", "subagent" => "support-bot",
  "match" => %{"dm" => true}}`); `:name`, the Agent's name when the push
  creates it. Returns the server's answer: `"version"`, `"changed"`,
  `"diff"`, `"summary"`, `"kept"` and `"subagents"`.
  """
  def define(%__MODULE__{} = client, agent, subagents, opts \\ []) when is_binary(agent) do
    body =
      %{
        "subagents" => Enum.map(List.wrap(subagents), &NornsSdk.Agent.to_body/1),
        "channels" => channels_body(Keyword.get(opts, :channels))
      }
      |> maybe_put("name", Keyword.get(opts, :name))

    data(put(client, "/api/v2/agents/#{URI.encode(agent)}", body))
  end

  defp channels_body(nil), do: []

  defp channels_body(channels) when is_map(channels),
    do:
      Enum.map(channels, fn {name, to} -> %{"name" => to_string(name), "to" => List.wrap(to)} end)

  defp channels_body(channels) when is_list(channels),
    do: Enum.map(channels, fn ch -> Map.new(ch, fn {k, v} -> {to_string(k), v} end) end)

  @doc """
  Pause an Agent: runs under way are cancelled, messages and hook deliveries
  are held, schedules skip, until `resume/2`. Returns the Agent.
  """
  def pause(%__MODULE__{} = client, agent),
    do: data(post(client, "/api/v2/agents/#{segment(agent)}/pause", %{}))

  @doc "Resume a paused Agent; what was held is delivered now."
  def resume(%__MODULE__{} = client, agent),
    do: data(post(client, "/api/v2/agents/#{segment(agent)}/resume", %{}))

  @doc """
  This UTC hour's and today's model spend against the caps:
  `%{"hourly" => %{"spent_usd", "cap_usd", "resets_at", "unpriced"}, "daily" => ..., "paused" => bool}`.
  Dollars are decimal strings.
  """
  def spend(%__MODULE__{} = client, agent),
    do: data(get(client, "/api/v2/agents/#{segment(agent)}/spend"))

  @doc """
  Cap an Agent's model spend in dollars per UTC hour and day:
  `hourly_usd:` and `daily_usd:` (a number or decimal string; `nil` removes
  the cap, and one left out is unchanged). Over a cap, the run fails
  `budget_exceeded` and the Agent pauses until the window ends. Needs a key
  over every Agent.
  """
  def set_spend_caps(%__MODULE__{} = client, agent, caps) when is_list(caps) do
    spend_caps =
      for {key, field} <- [hourly_usd: "hourly_usd", daily_usd: "daily_usd"],
          Keyword.has_key?(caps, key),
          into: %{} do
        {field, usd(caps[key])}
      end

    data(patch(client, "/api/v2/agents/#{segment(agent)}", %{"spend_caps" => spend_caps}))
  end

  defp usd(nil), do: nil
  defp usd(value), do: to_string(value)

  # --- Agent records (the /api/v2/agents resource itself) ---

  @doc """
  List the Agents this key can see, as plain maps. `archived: true` lists the
  archived ones.
  """
  @spec list_agent_records(t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_agent_records(%__MODULE__{} = client, opts \\ []) do
    query = if Keyword.get(opts, :archived) == true, do: "?archived=true", else: ""
    data(get(client, "/api/v2/agents" <> query))
  end

  @doc """
  Create an Agent called `name`. Options: `:slug`, `:workers`
  (`"shared"` or `"own"`) and `:definition_owner`; only those given are sent,
  and Norns fills in the rest. Returns the new Agent as a map. A creator key
  may only create Agents on shared workers.
  """
  @spec create_agent_record(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_agent_record(%__MODULE__{} = client, name, opts \\ []) do
    body =
      %{"name" => name}
      |> maybe_put("slug", opts[:slug])
      |> maybe_put("workers", opts[:workers])
      |> maybe_put("definition_owner", opts[:definition_owner])

    data(post(client, "/api/v2/agents", body))
  end

  @doc """
  Fetch one Agent, by slug or id. Returns the Agent map, including its
  `"subagents"`.
  """
  @spec get_agent_record(t(), String.t() | integer()) :: {:ok, map()} | {:error, term()}
  def get_agent_record(%__MODULE__{} = client, agent),
    do: data(get(client, "/api/v2/agents/#{segment(agent)}"))

  @doc """
  Delete an Agent, or archive it if it ever held a subagent (it is archived
  with its subagents; runs stay). Returns `:ok`. Answers
  `{:error, {409, body}}` when a subagent has a run in progress or for the
  default Agent, which can't be deleted. `force: true` archives even with a
  subagent run under way. A creator key gets `{:error, {403, body}}`.
  """
  @spec delete_agent_record(t(), String.t() | integer(), keyword()) :: :ok | {:error, term()}
  def delete_agent_record(%__MODULE__{} = client, agent, opts \\ []) do
    query = if Keyword.get(opts, :force) == true, do: "?force=true", else: ""
    delete(client, "/api/v2/agents/#{segment(agent)}" <> query)
  end

  @doc """
  Restore an archived Agent and the subagents archived with it. Returns the
  Agent map plus `"restored"` and `"skipped"`. A creator key gets
  `{:error, {403, body}}`.
  """
  @spec restore_agent_record(t(), String.t() | integer()) :: {:ok, map()} | {:error, term()}
  def restore_agent_record(%__MODULE__{} = client, agent),
    do: data(post(client, "/api/v2/agents/#{segment(agent)}/restore", %{}))

  @doc """
  The Agent's current definition: a map with `"number"`, `"diff"`,
  `"summary"`, `"inserted_at"` and `"definition"`. `{:error, {404, body}}`
  when none has been pushed.
  """
  @spec get_agent_definition(t(), String.t() | integer()) :: {:ok, map()} | {:error, term()}
  def get_agent_definition(%__MODULE__{} = client, agent),
    do: data(get(client, "/api/v2/agents/#{segment(agent)}/definition"))

  @doc """
  The Agent's definition versions: a list of maps with `"number"`, `"diff"`,
  `"summary"` and `"inserted_at"`.
  """
  @spec list_agent_versions(t(), String.t() | integer()) :: {:ok, [map()]} | {:error, term()}
  def list_agent_versions(%__MODULE__{} = client, agent),
    do: data(get(client, "/api/v2/agents/#{segment(agent)}/versions"))

  # --- Grants: who may ask whom ---

  @doc """
  An Agent's doors: who may ask it (`"incoming"`) and whom it may ask
  (`"outgoing"`).
  """
  @spec list_grants(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def list_grants(%__MODULE__{} = client, agent),
    do: data(get(client, "/api/v2/agents/#{segment(agent)}/grants"))

  @doc """
  Let `from_agent` ask `agent` at `door` (one of `agent`'s declared doors).
  The Agent being asked decides, so use a key that can see it. Option:
  `:expires_at`, an ISO 8601 time.
  """
  @spec create_grant(t(), integer() | String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_grant(%__MODULE__{} = client, agent, from_agent, door, opts \\ []) do
    body =
      %{"from" => from_agent, "door" => door}
      |> maybe_put("expires_at", Keyword.get(opts, :expires_at))

    data(post(client, "/api/v2/agents/#{segment(agent)}/grants", body))
  end

  @doc "Revoke a grant on `agent`, by the id `create_grant/5` or `list_grants/2` gave."
  @spec revoke_grant(t(), integer() | String.t(), integer() | String.t()) ::
          :ok | {:error, term()}
  def revoke_grant(%__MODULE__{} = client, agent, grant_id),
    do: delete(client, "/api/v2/agents/#{segment(agent)}/grants/#{segment(grant_id)}")

  # --- Goals ---

  @doc """
  The Agent's goals, newest first. Option: `:status` (comma-separated for
  several).
  """
  @spec list_goals(t(), integer() | String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def list_goals(%__MODULE__{} = client, agent, opts \\ []) do
    query = maybe_query([], :status, Keyword.get(opts, :status))
    data(get(client, "/api/v2/agents/#{segment(agent)}/goals" <> query_string(query)))
  end

  @doc """
  Give a subagent a goal to work toward over many runs (one open goal per
  subagent). Options: `:done_when`, `:metric`, `:deadline`, `:budget_usd`,
  `:status_note`, `:milestones`, `:fresh_runs`, `:checker`, `:review_cron`,
  `:review_timezone`, `:public` and `:public_tools`.
  """
  @spec create_goal(t(), integer() | String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_goal(%__MODULE__{} = client, agent, subagent, title, target, opts \\ []) do
    fields =
      ~w(done_when metric deadline budget_usd status_note milestones fresh_runs checker
         review_cron review_timezone public public_tools)a

    body =
      Enum.reduce(
        fields,
        %{"subagent" => subagent, "title" => title, "target" => target},
        fn field, acc -> maybe_put(acc, Atom.to_string(field), Keyword.get(opts, field)) end
      )

    data(post(client, "/api/v2/agents/#{segment(agent)}/goals", body))
  end

  @doc "One goal in full: milestones, status note, metric readings, spend and recent changes."
  @spec get_goal(t(), integer() | String.t(), integer() | String.t()) ::
          {:ok, map()} | {:error, term()}
  def get_goal(%__MODULE__{} = client, agent, goal_id),
    do: data(get(client, "/api/v2/agents/#{segment(agent)}/goals/#{segment(goal_id)}"))

  @doc """
  Change a goal as a person. `changes` is a map or keyword list of any goal
  field, `status` (`"paused"`, `"active"`, `"abandoned"`, `"done"`),
  `add_milestones`, `drop_milestones` (ids), `checker` (`""` removes it),
  `review_cron`, `public` and `public_tools`.
  """
  @spec update_goal(t(), integer() | String.t(), integer() | String.t(), map() | keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_goal(%__MODULE__{} = client, agent, goal_id, changes) do
    body = Map.new(changes, fn {k, v} -> {to_string(k), v} end)
    data(patch(client, "/api/v2/agents/#{segment(agent)}/goals/#{segment(goal_id)}", body))
  end

  @doc """
  A goal's log, newest first: notes, metric readings, milestones, status
  changes. Options: `:kind`, `:limit` and `:before_id` (entries older than
  that id).
  """
  @spec list_goal_entries(t(), integer() | String.t(), integer() | String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def list_goal_entries(%__MODULE__{} = client, agent, goal_id, opts \\ []) do
    query =
      []
      |> maybe_query(:kind, Keyword.get(opts, :kind))
      |> maybe_query(:limit, Keyword.get(opts, :limit))
      |> maybe_query(:before_id, Keyword.get(opts, :before_id))

    data(
      get(
        client,
        "/api/v2/agents/#{segment(agent)}/goals/#{segment(goal_id)}/entries" <>
          query_string(query)
      )
    )
  end

  @doc """
  Approve a milestone awaiting a person (`approve` true), or send it back
  (false). Option: `:note`.
  """
  @spec decide_milestone(
          t(),
          integer() | String.t(),
          integer() | String.t(),
          integer() | String.t(),
          boolean(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def decide_milestone(%__MODULE__{} = client, agent, goal_id, milestone_id, approve, opts \\ [])
      when is_boolean(approve) do
    body = maybe_put(%{"approve" => approve}, "note", Keyword.get(opts, :note))

    data(
      post(
        client,
        "/api/v2/agents/#{segment(agent)}/goals/#{segment(goal_id)}/milestones/#{segment(milestone_id)}/decide",
        body
      )
    )
  end

  defp query_string([]), do: ""
  defp query_string(query), do: "?" <> URI.encode_query(query)

  # --- Messages ---

  @doc """
  Send a message to an agent.

  Options: `:conversation_key`; `:source`, a label for where it came from
  (`"slack"`), recorded as the run's origin; `:origin_run_id`, the run that
  sent it (defaults to the serving run inside a tool, and is dropped if it is
  in another Agent); `:input_policy` (`"queue"`, `"steer"` or `"interrupt"`)
  for this message only; `:wait` and `:timeout`.

  With `wait: true`, a run superseded under steer is followed to the run that
  took over, and `result.run_id` is that run. Several sends can end on the
  same run, so post a run's answer once per `run_id`.
  """
  def send_message(%__MODULE__{} = client, agent, content, opts \\ []) do
    with {:ok, agent_id} <- resolve_agent_id(client, agent),
         {:ok, %{"run_id" => run_id} = resp} <- post_message(client, agent_id, content, opts) do
      if Keyword.get(opts, :wait, false) do
        await_result(client, run_id, opts)
      else
        {:ok, accepted_result(run_id, resp, opts)}
      end
    end
  end

  defp await_result(client, run_id, opts) do
    case poll_until_complete(client, run_id, Keyword.get(opts, :timeout, 30_000)) do
      {:ok, %RunResponse{} = run} ->
        {:ok,
         %MessageResult{
           run_id: run.run_id,
           status: run.status,
           output: run.output,
           conversation_key: Keyword.get(opts, :conversation_key),
           waiting_for: run.waiting_for
         }}

      error ->
        error
    end
  end

  defp accepted_result(run_id, resp, opts) do
    %MessageResult{
      run_id: run_id,
      status: Map.get(resp, "status", "accepted"),
      output: nil,
      conversation_key: Keyword.get(opts, :conversation_key)
    }
  end

  @doc """
  Answer a run that is parked on an `ask_human` question.

  Sending the agent a normal message with `send_message/4` does the same thing
  and is usually what a conversational client wants. Use `reply/3` when you
  want to answer one specific run — for example when an agent has several
  conversations parked at once.

  ## Example

      {:ok, result} = NornsSdk.Client.send_message(client, "support-bot", "Book it", wait: true)

      if NornsSdk.MessageResult.waiting?(result) do
        IO.puts(result.waiting_for.question)
        :ok = NornsSdk.Client.reply(client, result.run_id, "yes, go ahead")
      end
  """
  @spec reply(t(), integer(), String.t()) :: :ok | {:error, term()}
  def reply(%__MODULE__{} = client, run_id, answer) when is_binary(answer) do
    case post(client, "/api/v2/runs/#{run_id}/reply", %{"answer" => answer}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp message_body(content, opts) do
    %{"content" => content}
    |> maybe_put("conversation_key", Keyword.get(opts, :conversation_key))
    |> maybe_put("source", Keyword.get(opts, :source))
    |> maybe_put("input_policy", opts |> Keyword.get(:input_policy) |> maybe_string())
    |> maybe_put(
      "origin_run_id",
      Keyword.get_lazy(opts, :origin_run_id, &NornsSdk.current_run_id/0)
    )
  end

  defp maybe_string(nil), do: nil
  defp maybe_string(value), do: to_string(value)

  defp post_message(client, agent_id, content, opts) do
    body = message_body(content, opts)

    case post(client, "/api/v2/subagents/#{agent_id}/messages", body) do
      # The origin run is in another Agent: send without it.
      {:error, {422, %{"error" => %{"origin_run_id" => _}}}}
      when is_map_key(body, "origin_run_id") ->
        post(client, "/api/v2/subagents/#{agent_id}/messages", Map.delete(body, "origin_run_id"))

      result ->
        result
    end
  end

  # --- Runs ---

  def get_run(%__MODULE__{} = client, run_id) do
    case get(client, "/api/v2/runs/#{run_id}") do
      {:ok, %{"data" => run}} -> {:ok, RunResponse.from_map(run)}
      error -> error
    end
  end

  @doc """
  The account's runs, most recent first. Options: `:limit` (default 50),
  `:status`, `:agent_id` (a subagent id), and `:outcome`: runs whose newest
  outcome has that label, or `"any"` (has one) or `"none"`.
  """
  def list_runs(%__MODULE__{} = client, opts \\ []) do
    query =
      [limit: Keyword.get(opts, :limit, 50)]
      |> maybe_query(:status, Keyword.get(opts, :status))
      |> maybe_query(:subagent_id, Keyword.get(opts, :agent_id))
      |> maybe_query(:outcome, Keyword.get(opts, :outcome))

    case get(client, "/api/v2/runs?" <> URI.encode_query(query)) do
      {:ok, %{"data" => runs}} -> {:ok, Enum.map(runs, &RunResponse.from_map/1)}
      error -> error
    end
  end

  defp maybe_query(query, _key, nil), do: query
  defp maybe_query(query, key, value), do: query ++ [{key, value}]

  @doc """
  Record how a run turned out, any time after it: a short label (`"good"`,
  `"performed"`) and options `:score` (higher is better), `:text` and `:key`
  (a key the run already has is not recorded twice). The agent's history
  tools see outcomes, so it can look up what worked.
  """
  def record_outcome(%__MODULE__{} = client, run_id, label, opts \\ []) when is_binary(label) do
    body =
      %{"label" => label}
      |> maybe_put("score", Keyword.get(opts, :score))
      |> maybe_put("text", Keyword.get(opts, :text))
      |> maybe_put("key", Keyword.get(opts, :key))

    data(post(client, "/api/v2/runs/#{run_id}/outcomes", body))
  end

  @doc "A run's outcomes, oldest first."
  def list_outcomes(%__MODULE__{} = client, run_id),
    do: data(get(client, "/api/v2/runs/#{run_id}/outcomes"))

  @doc "Cancel a run under way."
  def cancel_run(%__MODULE__{} = client, run_id) do
    case post(client, "/api/v2/runs/#{run_id}/cancel", %{}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc "A run's trace summary, as a map."
  @spec get_run_summary(t(), String.t() | integer()) :: {:ok, map()} | {:error, term()}
  def get_run_summary(%__MODULE__{} = client, run_id),
    do: data(get(client, "/api/v2/runs/#{segment(run_id)}/summary"))

  @doc """
  Run a finished (failed or completed) run's user message again. Returns the
  accepted body, `{:ok, %{"status" => "accepted", "run_id" => id}}`, where
  `run_id` is the new run. Answers `{:error, {409, body}}` when the run is
  still in progress or the subagent is busy or paused, and
  `{:error, {422, body}}` when it has no user message.
  """
  @spec retry_run(t(), String.t() | integer()) :: {:ok, map()} | {:error, term()}
  def retry_run(%__MODULE__{} = client, run_id) do
    case post(client, "/api/v2/runs/#{segment(run_id)}/retry", %{}) do
      {:ok, body} -> {:ok, body}
      error -> error
    end
  end

  @doc """
  Fork a run from a step: creates a new run on the parent's history up to that
  step, in a fresh conversation, optionally with a new user message. A
  `:system_prompt` or `:model` override creates a variant subagent. Options:
  `:step` (where to fork), `:message`, `:system_prompt` and `:model`; only
  those given are sent. Returns the
  accepted body, `{:ok, %{"run_id" => id, "subagent_id" => id, "data" => run}}`.
  `{:error, {422, body}}` when the fork is invalid.
  """
  @spec fork_run(t(), String.t() | integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def fork_run(%__MODULE__{} = client, run_id, opts \\ []) do
    body =
      %{}
      |> maybe_put("step", opts[:step])
      |> maybe_put("message", opts[:message])
      |> maybe_put("system_prompt", opts[:system_prompt])
      |> maybe_put("model", opts[:model])

    case post(client, "/api/v2/runs/#{segment(run_id)}/fork", body) do
      {:ok, resp} -> {:ok, resp}
      error -> error
    end
  end

  def get_events(%__MODULE__{} = client, run_id) do
    case get(client, "/api/v2/runs/#{run_id}/events") do
      {:ok, %{"data" => events}} -> {:ok, Enum.map(events, &EventResponse.from_map/1)}
      error -> error
    end
  end

  # --- Subagent lifecycle ---

  @doc """
  Archive a subagent. Returns `:ok`. Answers `{:error, {409, body}}` when it
  has an active run; `force: true` archives it anyway.
  """
  @spec delete_subagent(t(), String.t() | integer(), keyword()) :: :ok | {:error, term()}
  def delete_subagent(%__MODULE__{} = client, subagent_id, opts \\ []) do
    query = if Keyword.get(opts, :force) == true, do: "?force=true", else: ""
    delete(client, "/api/v2/subagents/#{segment(subagent_id)}" <> query)
  end

  @doc """
  Restore an archived subagent. Returns the subagent map. Answers
  `{:error, {409, body}}` when a live subagent now has its name or its Agent
  is archived.
  """
  @spec restore_subagent(t(), String.t() | integer()) :: {:ok, map()} | {:error, term()}
  def restore_subagent(%__MODULE__{} = client, subagent_id),
    do: data(post(client, "/api/v2/subagents/#{segment(subagent_id)}/restore", %{}))

  @doc """
  A subagent's live state, as a map (`"status"` is `"stopped"` when it isn't
  running).
  """
  @spec get_subagent_status(t(), String.t() | integer()) :: {:ok, map()} | {:error, term()}
  def get_subagent_status(%__MODULE__{} = client, subagent_id),
    do: data(get(client, "/api/v2/subagents/#{segment(subagent_id)}/status"))

  @doc """
  A subagent's runs, as a list of maps. There are no filters or pagination;
  see `list_runs/2` for those.
  """
  @spec list_subagent_runs(t(), String.t() | integer()) :: {:ok, [map()]} | {:error, term()}
  def list_subagent_runs(%__MODULE__{} = client, subagent_id),
    do: data(get(client, "/api/v2/subagents/#{segment(subagent_id)}/runs"))

  # --- Tools ---

  @doc """
  The tools a subagent in this account can call now. Returns the whole body,
  `{:ok, %{"data" => tools, "meta" => availability}}`: `meta` says how many
  workers are connected and whether an LLM worker is available, which explains
  an empty list.
  """
  @spec list_tools(t()) :: {:ok, map()} | {:error, term()}
  def list_tools(%__MODULE__{} = client) do
    case get(client, "/api/v2/tools") do
      {:ok, body} -> {:ok, body}
      error -> error
    end
  end

  @doc """
  Per-tool health (calls, failures, latency, result size) over a window.
  Options: `:days` (Norns defaults to 7, at most 90) and `:subagent_id`; only
  those given are sent. Returns the whole body,
  `{:ok, %{"data" => rows, "meta" => %{"days" => days}}}`.
  """
  @spec tools_health(t(), keyword()) :: {:ok, map()} | {:error, term()}
  def tools_health(%__MODULE__{} = client, opts \\ []) do
    query =
      []
      |> maybe_query(:days, Keyword.get(opts, :days))
      |> maybe_query(:subagent_id, Keyword.get(opts, :subagent_id))

    case get(client, "/api/v2/tools/health" <> query_string(query)) do
      {:ok, body} -> {:ok, body}
      error -> error
    end
  end

  # --- Connectors ---

  @doc "The connector kinds a connection can be made from."
  @spec list_connectors(t()) :: {:ok, [map()]} | {:error, term()}
  def list_connectors(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/connectors"))

  # --- Connections ---

  @doc """
  Create a connection and return it. Options: `:config`, `:enabled`,
  `:hosted`, `:secrets` and `:agent`; only those given are sent and the server
  validates them. `:secrets` maps lowercase names to strings and is
  write-only: it is never returned. `:agent` is an agent id or slug; a key
  over all agents may leave it out, and any agent may then use the
  connection.
  """
  @spec create_connection(t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_connection(%__MODULE__{} = client, name, connector, opts \\ []) do
    body =
      Enum.reduce(
        ~w(config enabled hosted secrets agent)a,
        %{"name" => name, "connector" => connector},
        fn key, acc -> maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key)) end
      )

    data(post(client, "/api/v2/connections", body))
  end

  @doc "The connections this key can see. The server takes no filters."
  @spec list_connections(t()) :: {:ok, [map()]} | {:error, term()}
  def list_connections(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/connections"))

  @doc "One connection, with its `\"bindings\"`."
  @spec get_connection(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def get_connection(%__MODULE__{} = client, id),
    do: data(get(client, "/api/v2/connections/#{segment(id)}"))

  @doc """
  Change a connection and return it. Options: `:name`, `:config`, `:enabled`,
  `:hosted`, `:secrets` and `:agent`; only those given are sent, so
  `enabled: false` disables it.

  `:agent` decides who may use the connection, so leaving it out is not the
  same as passing `nil`: the server changes the agent whenever the key is
  present. Pass an agent id or slug to restrict the connection to that agent;
  pass `nil` or `""` to open it to any agent (allowed only for a key over all
  agents).
  """
  @spec update_connection(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_connection(%__MODULE__{} = client, id, opts \\ []) do
    body =
      Enum.reduce(~w(name config enabled hosted secrets)a, %{}, fn key, acc ->
        maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key))
      end)

    body = if Keyword.has_key?(opts, :agent), do: Map.put(body, "agent", opts[:agent]), else: body

    data(patch(client, "/api/v2/connections/#{segment(id)}", body))
  end

  @doc "Delete a connection. Returns `:ok`."
  @spec delete_connection(t(), integer() | String.t()) :: :ok | {:error, term()}
  def delete_connection(%__MODULE__{} = client, id),
    do: delete(client, "/api/v2/connections/#{segment(id)}")

  @doc """
  Recent messages through a connection. Option: `:limit`, sent only when
  given; the server defaults to 50 and clamps it to 1..200.
  """
  @spec list_connection_messages(t(), integer() | String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def list_connection_messages(%__MODULE__{} = client, id, opts \\ []) do
    query = maybe_query([], :limit, Keyword.get(opts, :limit))
    data(get(client, "/api/v2/connections/#{segment(id)}/messages" <> query_string(query)))
  end

  @doc """
  Route a connection's messages to a subagent and return the route.
  `subagent` is the subagent's name. Options: `:agent` (its agent's id or
  slug), `:match` (a map with `"dm"`, `"mention"`, `"chats"` and `"senders"`)
  and `:conversation` (`"thread"`, `"chat"` or `"sender"`); only those given
  are sent and the server validates them. Answers `{:error, {404, body}}` for
  no such connection and `{:error, {422, body}}` for a bad subagent or other
  invalid field.
  """
  @spec create_connection_route(t(), integer() | String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_connection_route(%__MODULE__{} = client, id, subagent, opts \\ []) do
    body =
      Enum.reduce(~w(agent match conversation)a, %{"subagent" => subagent}, fn key, acc ->
        maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key))
      end)

    data(post(client, "/api/v2/connections/#{segment(id)}/routes", body))
  end

  @doc "Delete a route from a connection. Returns `:ok`."
  @spec delete_connection_route(t(), integer() | String.t(), integer() | String.t()) ::
          :ok | {:error, term()}
  def delete_connection_route(%__MODULE__{} = client, id, route_id),
    do: delete(client, "/api/v2/connections/#{segment(id)}/routes/#{segment(route_id)}")

  # --- OAuth providers ---

  @doc """
  Register an OAuth app and return it. Options: `:name`, `:preset`,
  `:authorize_url`, `:token_url`, `:userinfo_url`, `:client_id`,
  `:client_secret`, `:scopes`, `:auth_params` and `:agent`; only those given
  are sent and the server validates them (a bad one is
  `{:error, {422, body}}`).

  `:preset` names a built-in service and fills in the URLs and scopes left
  out; without one, `:authorize_url`, `:token_url` and `:client_id` are
  required. `:name` defaults to the preset on the server. `:scopes` is a list
  of strings and `:auth_params` a map of extra authorize-URL parameters.
  `:client_secret` is write-only: only `"client_secret_set"` comes back.
  `:agent` is an agent id or slug; a key over all agents may leave it out, and
  any agent may then use the app.
  """
  @spec create_oauth_provider(t(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_oauth_provider(%__MODULE__{} = client, opts \\ []) do
    body =
      Enum.reduce(
        ~w(name preset authorize_url token_url userinfo_url client_id client_secret scopes
           auth_params agent)a,
        %{},
        fn key, acc -> maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key)) end
      )

    data(post(client, "/api/v2/oauth/providers", body))
  end

  @doc "The OAuth apps this key can see. The server takes no filters."
  @spec list_oauth_providers(t()) :: {:ok, [map()]} | {:error, term()}
  def list_oauth_providers(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/oauth/providers"))

  @doc "One OAuth app. `\"client_secret_set\"` says whether a secret is stored."
  @spec get_oauth_provider(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def get_oauth_provider(%__MODULE__{} = client, id),
    do: data(get(client, "/api/v2/oauth/providers/#{segment(id)}"))

  @doc """
  Change an OAuth app and return it. Options: `:name`, `:authorize_url`,
  `:token_url`, `:userinfo_url`, `:client_id`, `:client_secret`, `:scopes` and
  `:auth_params`; only those given are sent. The preset and the agent cannot
  be changed.

  `:userinfo_url` is the one value that can be cleared: it is sent whenever
  the option is present, so `userinfo_url: nil` sends null and clears it, and
  leaving it out keeps it. The others are required on the server, so `nil`
  leaves them alone; send `[]` or `%{}` to clear `:scopes` or `:auth_params`.
  `:client_secret` is write-only and rotates the stored one.
  """
  @spec update_oauth_provider(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_oauth_provider(%__MODULE__{} = client, id, opts \\ []) do
    body =
      Enum.reduce(
        ~w(name authorize_url token_url client_id client_secret scopes auth_params)a,
        %{},
        fn key, acc -> maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key)) end
      )

    body =
      if Keyword.has_key?(opts, :userinfo_url),
        do: Map.put(body, "userinfo_url", opts[:userinfo_url]),
        else: body

    data(patch(client, "/api/v2/oauth/providers/#{segment(id)}", body))
  end

  @doc "Delete an OAuth app. Returns `:ok`."
  @spec delete_oauth_provider(t(), integer() | String.t()) :: :ok | {:error, term()}
  def delete_oauth_provider(%__MODULE__{} = client, id),
    do: delete(client, "/api/v2/oauth/providers/#{segment(id)}")

  # --- OAuth grants ---

  @doc "The grants people made with this key's OAuth apps. The server takes no filters."
  @spec list_oauth_grants(t()) :: {:ok, [map()]} | {:error, term()}
  def list_oauth_grants(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/oauth/grants"))

  @doc "Revoke an OAuth grant. Returns `:ok`."
  @spec delete_oauth_grant(t(), integer() | String.t()) :: :ok | {:error, term()}
  def delete_oauth_grant(%__MODULE__{} = client, id),
    do: delete(client, "/api/v2/oauth/grants/#{segment(id)}")

  # --- Credentials ---

  @doc """
  Create a credential (a secret tools use through the gateway without seeing
  it) and return it. `name` is lowercase letters, digits, `-` and `_`.
  Options: `:hosts`, `:oauth_provider`, `:kind`, `:app_id`, `:secret` and
  `:agent`; only those given are sent and the server validates them.

  `:hosts` are the only hosts the secret is ever sent to; at least one is
  required (a `"github_app"` defaults to `api.github.com`). `:kind` is
  `"secret"` (the default) or `"github_app"`, where `:secret` is the app's
  private key and `:app_id` its id. `:oauth_provider` names an OAuth app to
  use the caller's own token instead of a stored secret; otherwise `:secret`
  is required. `:secret` is write-only: only `"secret_set"` comes back.
  `:agent` is an agent id or slug; a key over all agents may leave it out, and
  any agent may then use the credential.
  """
  @spec create_credential(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_credential(%__MODULE__{} = client, name, opts \\ []) do
    body =
      Enum.reduce(
        ~w(hosts oauth_provider kind app_id secret agent)a,
        %{"name" => name},
        fn key, acc -> maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key)) end
      )

    data(post(client, "/api/v2/credentials", body))
  end

  @doc "The credentials this key can see, without their secrets. The server takes no filters."
  @spec list_credentials(t()) :: {:ok, [map()]} | {:error, term()}
  def list_credentials(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/credentials"))

  @doc "One credential. `\"secret_set\"` says whether a secret is stored."
  @spec get_credential(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def get_credential(%__MODULE__{} = client, id),
    do: data(get(client, "/api/v2/credentials/#{segment(id)}"))

  @doc """
  Change a credential and return it. Options: `:hosts`, `:app_id` and
  `:secret` (write-only; rotates the stored one); only those given are sent.
  Nothing can be cleared: the server keeps the stored `:app_id` when it is
  null or empty, and `:hosts` must stay non-empty.
  """
  @spec update_credential(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_credential(%__MODULE__{} = client, id, opts \\ []) do
    body =
      Enum.reduce(~w(hosts app_id secret)a, %{}, fn key, acc ->
        maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key))
      end)

    data(patch(client, "/api/v2/credentials/#{segment(id)}", body))
  end

  @doc "Delete a credential; every stand-in for it stops working. Returns `:ok`."
  @spec delete_credential(t(), integer() | String.t()) :: :ok | {:error, term()}
  def delete_credential(%__MODULE__{} = client, id),
    do: delete(client, "/api/v2/credentials/#{segment(id)}")

  @doc """
  Stand-ins for work an Agent does outside any run: an owner's Send on a
  card, a mail watch. `credentials` are names, each of which one of the
  Agent's live subagents must use. `agent` is an agent id or slug. Option:
  `:person`, sent only when given and not empty; it defaults to the first
  `person:` owner of such a subagent, and must own it.

  Returns `{:ok, %{"person" => ..., "stand_ins" => %{name => "nst_..."},
  "agent_id" => id, "expires_in" => 300}}`. A stand-in is a placeholder, never
  the secret, and lasts about five minutes, so ask again for each piece of
  work; the worker sends its requests through the gateway
  (`<url>/gateway/<host>`) with it. The server answers `422` (so
  `{:error, {422, body}}`) when a credential is not used by a live subagent
  or has no owner, or when `:person` does not own it.
  """
  @spec stand_ins(t(), integer() | String.t(), [String.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def stand_ins(%__MODULE__{} = client, agent, credentials, opts \\ [])
      when is_list(credentials) do
    body =
      case Keyword.get(opts, :person) do
        person when person in [nil, ""] -> %{}
        person -> %{"person" => person}
      end

    data(
      post(
        client,
        "/api/v2/credentials/stand-ins",
        Map.merge(body, %{"agent" => agent, "credentials" => credentials})
      )
    )
  end

  # --- Run webhooks ---
  # The server POSTs run events (run.waiting, run.completed, run.failed,
  # run.superseded) to your URL.

  @doc """
  Create a run webhook and return it. `url` must be http(s). Options:
  `:events` (a subset of `run.waiting`, `run.completed`, `run.failed` and
  `run.superseded`), `:enabled` and `:agent` (an agent id or slug; a key over
  all agents may leave it out, and the webhook then hears every agent); only
  those given are sent.

  **The signing secret is in the returned map (`"secret"`) in this response
  only and is never shown again, so store it now.** The server generates it;
  the client cannot choose one.
  """
  @spec create_run_webhook(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_run_webhook(%__MODULE__{} = client, url, opts \\ []) do
    body =
      Enum.reduce(~w(events enabled agent)a, %{"url" => url}, fn key, acc ->
        maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key))
      end)

    data(post(client, "/api/v2/run_webhooks", body))
  end

  @doc "The run webhooks this key can see, without their secrets. The server takes no filters."
  @spec list_run_webhooks(t()) :: {:ok, [map()]} | {:error, term()}
  def list_run_webhooks(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/run_webhooks"))

  @doc "One run webhook (without its secret)."
  @spec get_run_webhook(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def get_run_webhook(%__MODULE__{} = client, id),
    do: data(get(client, "/api/v2/run_webhooks/#{segment(id)}"))

  @doc """
  Change a run webhook and return it. Options: `:url`, `:events` and
  `:enabled`; only those given are sent, so `enabled: false` disables it. The
  secret and the agent are fixed.
  """
  @spec update_run_webhook(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_run_webhook(%__MODULE__{} = client, id, opts \\ []) do
    body =
      Enum.reduce(~w(url events enabled)a, %{}, fn key, acc ->
        maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key))
      end)

    data(patch(client, "/api/v2/run_webhooks/#{segment(id)}", body))
  end

  @doc "Delete a run webhook. Returns `:ok`."
  @spec delete_run_webhook(t(), integer() | String.t()) :: :ok | {:error, term()}
  def delete_run_webhook(%__MODULE__{} = client, id),
    do: delete(client, "/api/v2/run_webhooks/#{segment(id)}")

  @doc """
  Deliver a sample `run.test` event to the webhook now and report what
  happened. Returns `{:ok, result}` where `result` is one of:

    * `%{"status" => "delivered"}`
    * `%{"status" => "rejected", "http_status" => 500}` (the receiver
      answered non-2xx)
    * `%{"status" => "unreachable", "error" => "..."}`

  The server answers the last two with HTTP 502, but that body is the result
  of the test, so it is returned as `{:ok, result}`, not as an error. Other
  failures (401, 404, ...) are `{:error, {status, body}}`.
  """
  @spec test_run_webhook(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def test_run_webhook(%__MODULE__{} = client, id) do
    case post(client, "/api/v2/run_webhooks/#{segment(id)}/test", %{}) do
      {:error, {502, %{"data" => %{"status" => _} = result}}} -> {:ok, result}
      other -> data(other)
    end
  end

  # --- Triggers ---
  # Start a subagent's run on a schedule ("schedule"), when an event arrives
  # ("event") or once ("once").

  @doc """
  Create a trigger and return it. `subagent_id` is the subagent to run,
  `message` what it is told. Options: `:kind` (`"schedule"`, the server
  default, `"event"` or `"once"`), `:cron`, `:timezone`, `:event`,
  `:event_filter`, `:conversation_key`, `:enabled`, `:fire_at` and `:post_to`
  (a map like `%{"connection" => id_or_name, "chat" => chat_id_or_name}`
  that posts the result to a chat); only those given are sent and the server
  validates them. A trigger that is invalid for its kind is
  `{:error, {422, body}}`.
  """
  @spec create_trigger(t(), integer() | String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_trigger(%__MODULE__{} = client, subagent_id, name, message, opts \\ []) do
    body =
      Enum.reduce(
        ~w(kind cron timezone event event_filter conversation_key enabled fire_at post_to)a,
        %{"subagent_id" => subagent_id, "name" => name, "message" => message},
        fn key, acc -> maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key)) end
      )

    data(post(client, "/api/v2/triggers", body))
  end

  @doc "The triggers this key can see. Option: `:subagent_id`, sent only when given."
  @spec list_triggers(t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_triggers(%__MODULE__{} = client, opts \\ []) do
    query = maybe_query([], :subagent_id, Keyword.get(opts, :subagent_id))
    data(get(client, "/api/v2/triggers" <> query_string(query)))
  end

  @doc "One trigger."
  @spec get_trigger(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def get_trigger(%__MODULE__{} = client, id),
    do: data(get(client, "/api/v2/triggers/#{segment(id)}"))

  @doc """
  Change a trigger and return it. Options: `:name`, `:kind`, `:cron`,
  `:timezone`, `:event`, `:event_filter`, `:message`, `:conversation_key`,
  `:enabled`, `:fire_at` and `:post_to`; only those given are sent, so
  `enabled: false` disables it. The subagent cannot change.

  The server re-validates the whole trigger on every update, so the fields its
  kind needs must be set afterwards (`{:error, {422, body}}` if not).

  `:cron`, `:event`, `:conversation_key`, `:fire_at` and `:post_to` can be
  cleared: they are sent whenever the option is present, so `post_to: nil`
  sends null and clears it, and leaving the option out keeps the value. The
  others are left alone when `nil`.
  """
  @spec update_trigger(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_trigger(%__MODULE__{} = client, id, opts \\ []) do
    body =
      Enum.reduce(
        ~w(name kind timezone event_filter message enabled)a,
        %{},
        fn key, acc -> maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key)) end
      )

    body =
      Enum.reduce(~w(cron event conversation_key fire_at post_to)a, body, fn key, acc ->
        if Keyword.has_key?(opts, key),
          do: Map.put(acc, Atom.to_string(key), opts[key]),
          else: acc
      end)

    data(patch(client, "/api/v2/triggers/#{segment(id)}", body))
  end

  @doc "Delete a trigger. Returns `:ok`."
  @spec delete_trigger(t(), integer() | String.t()) :: :ok | {:error, term()}
  def delete_trigger(%__MODULE__{} = client, id),
    do: delete(client, "/api/v2/triggers/#{segment(id)}")

  @doc """
  Fire a trigger now, outside its schedule. This does not use up the next
  scheduled firing. Returns the server's answer as it is, not unwrapped from
  `"data"`: `{:ok, %{"status" => "accepted", "run_id" => 42}}`. When the agent
  is busy the answer is `{:error, {409, %{"error" => "agent is busy"}}}`; no
  such trigger is `{:error, {404, body}}`.
  """
  @spec fire_trigger(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def fire_trigger(%__MODULE__{} = client, id) do
    case post(client, "/api/v2/triggers/#{segment(id)}/fire", %{}) do
      {:ok, body} -> {:ok, body}
      other -> other
    end
  end

  # --- Events ---

  @doc """
  Deliver an event to the account's event triggers. `event` is a lowercase
  name matching `[a-z0-9][a-z0-9_.:-]{0,99}`. Option: `:payload`, a map (a
  JSON object), sent only when given.

  Returns the server's answer as it is, not unwrapped from `"data"`:
  `{:ok, %{"status" => "accepted", "event" => name, "fired" => [...],
  "skipped" => [...]}}`. `"fired"` lists the triggers that started a run;
  `"skipped"` those that matched but did not (a busy conversation, most
  often). An event nobody subscribed to is accepted with both lists empty. A
  malformed name or payload is `{:error, {422, body}}`.
  """
  @spec send_event(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def send_event(%__MODULE__{} = client, event, opts \\ []) do
    body = maybe_put(%{"event" => event}, "payload", Keyword.get(opts, :payload))

    case post(client, "/api/v2/events", body) do
      {:ok, body} -> {:ok, body}
      other -> other
    end
  end

  @doc """
  The latest events in the key's scope, newest first, with their deliveries.
  Options: `:event`, an event name to filter by, and `:limit` (clamped to
  1..200 by the server, 50 when omitted); each is sent only when given. There
  is no pagination.
  """
  @spec list_events(t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_events(%__MODULE__{} = client, opts \\ []) do
    query =
      []
      |> maybe_query(:event, Keyword.get(opts, :event))
      |> maybe_query(:limit, Keyword.get(opts, :limit))

    data(get(client, "/api/v2/events" <> query_string(query)))
  end

  # --- Hooks ---
  # An inbound webhook: an outside service POSTs to the hook's URL and the
  # server starts a run. Sending to that URL is not part of this client.

  @doc """
  Create a hook and return it. Options: `:message_path` and
  `:conversation_key_path` (where in the incoming JSON to read the run's
  message and conversation key), `:signature_type`, `:signing_secret` and
  `:enabled`; only those given are sent and the server validates them (a bad
  one is `{:error, {422, body}}`).

  `:signature_type` is `"none"` (the server default), `"github"`, `"stripe"`
  or `"slack"`; anything but `"none"` needs `:signing_secret`, which is
  write-only and never returned.

  There is no `:token` option: the server generates it, and the returned map
  carries `"token"` and `"path"`.
  """
  @spec create_hook(t(), integer() | String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_hook(%__MODULE__{} = client, subagent_id, name, opts \\ []) do
    body =
      Enum.reduce(
        ~w(message_path conversation_key_path signature_type signing_secret enabled)a,
        %{"subagent_id" => subagent_id, "name" => name},
        fn key, acc -> maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key)) end
      )

    data(post(client, "/api/v2/hooks", body))
  end

  @doc "The hooks this key can see. The server takes no filters."
  @spec list_hooks(t()) :: {:ok, [map()]} | {:error, term()}
  def list_hooks(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/hooks"))

  @doc """
  One hook, with its `"token"` and `"path"` but never its signing secret.
  """
  @spec get_hook(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def get_hook(%__MODULE__{} = client, id),
    do: data(get(client, "/api/v2/hooks/#{segment(id)}"))

  @doc """
  Change a hook and return it. Options: `:name`, `:message_path`,
  `:conversation_key_path`, `:signature_type`, `:signing_secret` and
  `:enabled`; only those given are sent, so `enabled: false` disables it. The
  subagent and the token are fixed. The server re-validates the whole hook on
  every update (`{:error, {422, body}}`).

  `:message_path` and `:conversation_key_path` can be cleared: they are sent
  whenever the option is present, so `message_path: nil` sends null and clears
  it, and leaving the option out keeps the value. The others are left alone
  when `nil`.
  """
  @spec update_hook(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_hook(%__MODULE__{} = client, id, opts \\ []) do
    body =
      Enum.reduce(~w(name signature_type signing_secret enabled)a, %{}, fn key, acc ->
        maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key))
      end)

    body =
      Enum.reduce(~w(message_path conversation_key_path)a, body, fn key, acc ->
        if Keyword.has_key?(opts, key),
          do: Map.put(acc, Atom.to_string(key), opts[key]),
          else: acc
      end)

    data(patch(client, "/api/v2/hooks/#{segment(id)}", body))
  end

  @doc "Delete a hook. Returns `:ok`."
  @spec delete_hook(t(), integer() | String.t()) :: :ok | {:error, term()}
  def delete_hook(%__MODULE__{} = client, id),
    do: delete(client, "/api/v2/hooks/#{segment(id)}")

  # --- Run groups ---
  # A run group collects an agent's runs under one optional spend budget.
  # Create, get, update, close and cancel return the group plus `"runs"`
  # (counts by status), `"spent_usd"` and `"unpriced"`; the list returns plain
  # groups. An unknown agent or group (or a non-integer group id) is
  # `{:error, {404, body}}`.

  @doc """
  The agent's run groups. Option: `:status`, sent only when given; a status
  the server does not know is ignored, so every group comes back.
  """
  @spec list_run_groups(t(), integer() | String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def list_run_groups(%__MODULE__{} = client, agent, opts \\ []) do
    query = maybe_query([], :status, Keyword.get(opts, :status))
    data(get(client, "/api/v2/agents/#{segment(agent)}/groups" <> query_string(query)))
  end

  @doc """
  Create a run group for an agent and return it. Options: `:name` (up to 200
  characters), `:budget_usd` (above 0) and `:metadata` (a map); only those
  given are sent. A budget that is not above 0 or a name that is too long is
  `{:error, {422, body}}`.
  """
  @spec create_run_group(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_run_group(%__MODULE__{} = client, agent, opts \\ []) do
    body =
      Enum.reduce(~w(name budget_usd metadata)a, %{}, fn key, acc ->
        maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key))
      end)

    data(post(client, "/api/v2/agents/#{segment(agent)}/groups", body))
  end

  @doc "One run group, with its run counts by status, spent USD and unpriced runs."
  @spec get_run_group(t(), integer() | String.t(), integer() | String.t()) ::
          {:ok, map()} | {:error, term()}
  def get_run_group(%__MODULE__{} = client, agent, group_id),
    do: data(get(client, "/api/v2/agents/#{segment(agent)}/groups/#{segment(group_id)}"))

  @doc """
  Change a run group and return it. Options: `:name`, `:budget_usd` and
  `:metadata`. Each is sent whenever the option is present, even as `nil`:
  `name: nil` clears the name and `budget_usd: nil` removes the spend cap,
  while leaving an option out keeps the value. A budget that is not above 0
  or a name over 200 characters is `{:error, {422, body}}`.
  """
  @spec update_run_group(t(), integer() | String.t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_run_group(%__MODULE__{} = client, agent, group_id, opts \\ []) do
    body =
      Enum.reduce(~w(name budget_usd metadata)a, %{}, fn key, acc ->
        if Keyword.has_key?(opts, key),
          do: Map.put(acc, Atom.to_string(key), opts[key]),
          else: acc
      end)

    data(patch(client, "/api/v2/agents/#{segment(agent)}/groups/#{segment(group_id)}", body))
  end

  @doc """
  The runs in a run group. Options: `:status` and `:limit`, sent only when
  given. The server returns 100 runs by default and at most 500.
  """
  @spec list_run_group_runs(t(), integer() | String.t(), integer() | String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def list_run_group_runs(%__MODULE__{} = client, agent, group_id, opts \\ []) do
    query =
      []
      |> maybe_query(:status, Keyword.get(opts, :status))
      |> maybe_query(:limit, Keyword.get(opts, :limit))

    data(
      get(
        client,
        "/api/v2/agents/#{segment(agent)}/groups/#{segment(group_id)}/runs" <> query_string(query)
      )
    )
  end

  @doc "Close a run group (no new runs join it) and return it. Closing a closed group is fine."
  @spec close_run_group(t(), integer() | String.t(), integer() | String.t()) ::
          {:ok, map()} | {:error, term()}
  def close_run_group(%__MODULE__{} = client, agent, group_id),
    do: data(post(client, "/api/v2/agents/#{segment(agent)}/groups/#{segment(group_id)}/close", %{}))

  @doc "Cancel a run group and return it. Cancelling a cancelled group is fine."
  @spec cancel_run_group(t(), integer() | String.t(), integer() | String.t()) ::
          {:ok, map()} | {:error, term()}
  def cancel_run_group(%__MODULE__{} = client, agent, group_id),
    do: data(post(client, "/api/v2/agents/#{segment(agent)}/groups/#{segment(group_id)}/cancel", %{}))

  # --- Sessions ---
  # A session is one conversation with an agent: its messages and runs.

  @doc """
  The sessions this key can see, newest-updated first, as a list of maps
  (no paging). Options, each sent only when given: `:limit` (the server
  defaults to 100 and caps it at 500), `:archived` (`true` lists only the
  archived sessions, otherwise only the others) and `:subagents` (`false`
  leaves out subagent child conversations, which the server includes by
  default).
  """
  @spec list_sessions(t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_sessions(%__MODULE__{} = client, opts \\ []) do
    query =
      []
      |> maybe_query(:limit, Keyword.get(opts, :limit))
      |> maybe_query(:archived, bool_param(Keyword.get(opts, :archived)))
      |> maybe_query(:subagents, bool_param(Keyword.get(opts, :subagents)))

    data(get(client, "/api/v2/sessions" <> query_string(query)))
  end

  @doc """
  One session, with its `"messages"` and `"runs"`. An archived session can
  still be read by id. `{:error, {404, body}}` if it is unknown or out of
  scope.
  """
  @spec get_session(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def get_session(%__MODULE__{} = client, id),
    do: data(get(client, "/api/v2/sessions/#{segment(id)}"))

  @doc """
  Rename a session and return it (without its messages). The only option is
  `:title`; it is sent whenever the option is present, so `title: nil` or an
  empty title sends null or `""` and clears the title. Without `:title`
  nothing is changed. The server trims the title and cuts it to 200
  characters.
  """
  @spec update_session(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_session(%__MODULE__{} = client, id, opts) do
    body =
      if Keyword.has_key?(opts, :title),
        do: %{"title" => opts[:title]},
        else: %{}

    data(patch(client, "/api/v2/sessions/#{segment(id)}", body))
  end

  @doc """
  Archive a session; it is not deleted. Its messages, runs and events stay,
  it leaves the list and its live process stops. `restore_session/2` undoes
  it. Returns `:ok`.

  While the session's latest run is active (pending, running or waiting) the
  server refuses with `{:error, {409, body}}`; `force: true` archives it
  anyway. `:force` is sent only when given. An unknown session is
  `{:error, {404, body}}`.
  """
  @spec delete_session(t(), integer() | String.t(), keyword()) :: :ok | {:error, term()}
  def delete_session(%__MODULE__{} = client, id, opts \\ []) do
    query = maybe_query([], :force, bool_param(Keyword.get(opts, :force)))
    delete(client, "/api/v2/sessions/#{segment(id)}" <> query_string(query))
  end

  @doc "Bring an archived session back and return it (`\"archived_at\"` is null again)."
  @spec restore_session(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def restore_session(%__MODULE__{} = client, id),
    do: data(post(client, "/api/v2/sessions/#{segment(id)}/restore", %{}))

  # --- Keys ---
  # Account-wide admin: only a key over every agent may call these, any other
  # key gets `{:error, {403, body}}`. Keys are addressed by name, not id.

  @doc """
  Create an API key and return it: `"name"`, `"scope"`, `"inserted_at"` and
  `"token"`. The `"token"` is in this response only: the server keeps just a
  hash and `list_keys/1` never includes it, so save it now.

  `name` is 1 to 100 characters and unique in the account (a duplicate or
  other invalid value is `{:error, {422, body}}`). `scope` is a map or a
  keyword list (its keys may be atoms or strings and are sent as strings):

    * an API key: `%{kind: "api", agents: "all"}`; `agents` is `"all"`,
      `"created"` (a creator key that makes agents and sees only those) or a
      list of agent ids or slugs, and `acts_for_people: true` is optional
    * a worker key: `%{kind: "worker", gard_id: 3, capabilities: ["llm",
      "tools"]}`; `gard_id` is a gard of the account and `capabilities` a
      non-empty subset of `"llm"` and `"tools"`
  """
  @spec create_key(t(), String.t(), map() | keyword()) :: {:ok, map()} | {:error, term()}
  def create_key(%__MODULE__{} = client, name, scope) do
    scope = Map.new(scope, fn {key, value} -> {to_string(key), value} end)
    data(post(client, "/api/v2/keys", %{"name" => name, "scope" => scope}))
  end

  @doc """
  The account's keys, each with `"name"`, `"scope"` and `"inserted_at"`.
  Tokens are never included.
  """
  @spec list_keys(t()) :: {:ok, [map()]} | {:error, term()}
  def list_keys(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/keys"))

  @doc """
  Revoke a key by name. Its next request is a 401, and a worker connected on
  a revoked worker key is disconnected. Returns `:ok`; an unknown name is
  `{:error, {404, body}}`.

  The name is sent as one path segment, so a `/` in it is percent-encoded.
  Raises `ArgumentError` for `""`, `"."` and `".."`, which would address
  another route.
  """
  @spec delete_key(t(), String.t()) :: :ok | {:error, term()}
  def delete_key(%__MODULE__{} = client, name),
    do: delete(client, "/api/v2/keys/#{key_segment(name)}")

  @doc """
  Replace a key by name and return it: `"name"`, `"scope"`, `"inserted_at"`
  and a new `"token"`. The `"token"` is in this response only, so save it
  now. Admin: only a key over every agent may call this, any other key gets
  `{:error, {403, body}}`; an unknown name is `{:error, {404, body}}`.

  The name is sent as one path segment, so a `/` in it is percent-encoded.
  Raises `ArgumentError` for `""`, `"."` and `".."`.
  """
  @spec rotate_key(t(), String.t()) :: {:ok, map()} | {:error, term()}
  def rotate_key(%__MODULE__{} = client, name),
    do: data(post(client, "/api/v2/keys/#{key_segment(name)}/rotate", %{}))

  # --- Creator keys ---
  # For an app that makes a key for each of its users. Only a key with
  # `mints_creator_keys` may call these, any other key gets
  # `{:error, {403, body}}`. A creator key is over the agents it creates
  # (`"agents" => "created"`) and is addressed by name. An app sees and
  # changes only the keys it made: any other name is `{:error, {404, body}}`.

  @doc """
  Make a creator key named `name` and return it: `"name"`, `"scope"`,
  `"inserted_at"` and `"token"`. The `"token"` is in this response only: the
  server keeps just a hash and `list_creator_keys/1` never includes it, so
  save it now. An invalid or duplicate `name` is `{:error, {422, body}}`.
  """
  @spec create_creator_key(t(), String.t()) :: {:ok, map()} | {:error, term()}
  def create_creator_key(%__MODULE__{} = client, name),
    do: data(post(client, "/api/v2/creator_keys", %{"name" => name}))

  @doc """
  The creator keys this key made, each with `"name"`, `"scope"` and
  `"inserted_at"`. Tokens are never included.
  """
  @spec list_creator_keys(t()) :: {:ok, [map()]} | {:error, term()}
  def list_creator_keys(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/creator_keys"))

  @doc """
  Revoke a creator key by name. Returns `:ok`. Its agents stay, for the
  account's admin keys to manage.

  The name is sent as one path segment, so a `/` in it is percent-encoded.
  Raises `ArgumentError` for `""`, `"."` and `".."`.
  """
  @spec delete_creator_key(t(), String.t()) :: :ok | {:error, term()}
  def delete_creator_key(%__MODULE__{} = client, name),
    do: delete(client, "/api/v2/creator_keys/#{key_segment(name)}")

  @doc """
  Replace a creator key by name and return it, with a new `"token"` that is
  in this response only, so save it now. The key keeps its agents.

  The name is sent as one path segment, so a `/` in it is percent-encoded.
  Raises `ArgumentError` for `""`, `"."` and `".."`.
  """
  @spec rotate_creator_key(t(), String.t()) :: {:ok, map()} | {:error, term()}
  def rotate_creator_key(%__MODULE__{} = client, name),
    do: data(post(client, "/api/v2/creator_keys/#{key_segment(name)}/rotate", %{}))

  @doc """
  One creator key this key made, by name: `"name"`, `"scope"`, `"inserted_at"`,
  `"spend_caps"` and `"spend"`, which is keyed by window, each
  `%{"spent_usd" => ..., "resets_at" => ...}`. Dollars are decimal strings.
  A key this one did not make is `{:error, {404, body}}`.

  The name is sent as one path segment, so a `/` in it is percent-encoded.
  Raises `ArgumentError` for `""`, `"."` and `".."`.
  """
  @spec get_creator_key(t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_creator_key(%__MODULE__{} = client, name),
    do: data(get(client, "/api/v2/creator_keys/#{key_segment(name)}"))

  @doc """
  Change a creator key's spend caps, by name, and return it as
  `get_creator_key/2` does. `spend_caps` is required: `hourly_usd:` and
  `daily_usd:` in dollars (a number or decimal string; `nil` removes the cap,
  and one left out is unchanged). A `daily_usd:` over the minting key's
  `minted_daily_cap_usd`, or no caps at all, is `{:error, {422, body}}`. A key
  this one did not make is `{:error, {404, body}}`.

  The name is sent as one path segment, so a `/` in it is percent-encoded.
  Raises `ArgumentError` for `""`, `"."` and `".."`.
  """
  @spec update_creator_key(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_creator_key(%__MODULE__{} = client, name, spend_caps) when is_list(spend_caps) do
    caps =
      for {key, field} <- [hourly_usd: "hourly_usd", daily_usd: "daily_usd"],
          Keyword.has_key?(spend_caps, key),
          into: %{} do
        {field, usd(spend_caps[key])}
      end

    data(patch(client, "/api/v2/creator_keys/#{key_segment(name)}", %{"spend_caps" => caps}))
  end

  # --- Workers ---

  @doc """
  The workers connected to the account right now (serverless workers that
  are not connected are not listed). Each map has `"worker_id"`,
  `"capabilities"`, `"tools"`, `"tool_count"`, `"packs"`, `"gard"`,
  `"agents"`, `"shared"`, `"draining"`, `"serverless"` and `"connected_at"`.
  Needs a key over every agent, else `{:error, {403, body}}`.
  """
  @spec list_workers(t()) :: {:ok, [map()]} | {:error, term()}
  def list_workers(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/workers"))

  # --- Serverless workers ---
  # A serverless worker is declared once (a wake URL and its tools); Norns
  # wakes it when work arrives. These are the declarations, identified by
  # their numeric `"id"`, not by `worker_id`. All of them need a key over every
  # agent, else `{:error, {403, body}}` (see `list_workers/1`).

  @doc """
  Declare a serverless worker and return it. `worker_id` is unique in the
  account (a taken one is `{:error, {422, body}}`) and `wake_url` is the
  http(s) URL Norns calls to wake it. Options (only those given are sent, so
  `enabled: false` is sent):

    * `:tools` - a list of maps, each with `"name"`, `"description"` and
      `"input_schema"` (and an optional `"pack"`)
    * `:capabilities` - a non-empty subset of `"llm"` and `"tools"` (server
      default `["tools"]`)
    * `:enabled` - server default `true`
    * `:agents` - `"all"` or a non-empty list of agent ids or slugs (server
      default: the default agent only)

  The server validates them; a bad one is `{:error, {422, body}}`. Needs a key
  over every agent, else `{:error, {403, body}}`.

  **The signing secret is in the returned map (`"secret"`) in this response
  only and is never shown again (list and get leave it out), so store it
  now.** The server generates it; there is no `:secret` option.
  """
  @spec create_serverless_worker(t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_serverless_worker(%__MODULE__{} = client, worker_id, wake_url, opts \\ []) do
    body =
      Enum.reduce(
        ~w(tools capabilities enabled agents)a,
        %{"worker_id" => worker_id, "wake_url" => wake_url},
        fn key, acc -> maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key)) end
      )

    data(post(client, "/api/v2/serverless_workers", body))
  end

  @doc """
  The account's serverless workers: the declarations, sleeping ones included
  (unlike `list_workers/1`, which lists only connected workers). Each map has
  the live state (`"awake"`, `"last_woken_at"`) and never the secret. The
  server takes no filters. Needs a key over every agent, else
  `{:error, {403, body}}`.
  """
  @spec list_serverless_workers(t()) :: {:ok, [map()]} | {:error, term()}
  def list_serverless_workers(%__MODULE__{} = client),
    do: data(get(client, "/api/v2/serverless_workers"))

  @doc """
  One serverless worker, without its secret. `id` is the numeric `"id"` in the
  returned maps, not the `worker_id`. `{:error, {404, body}}` if there is no
  such worker. Needs a key over every agent, else `{:error, {403, body}}`.
  """
  @spec get_serverless_worker(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def get_serverless_worker(%__MODULE__{} = client, id),
    do: data(get(client, "/api/v2/serverless_workers/#{segment(id)}"))

  @doc """
  Change a serverless worker and return it, without its secret. Options:
  `:worker_id`, `:wake_url`, `:tools`, `:capabilities`, `:enabled` and
  `:agents`, which mean what they do in `create_serverless_worker/4`. Only
  those given are sent (`nil` leaves a field alone), so `enabled: false`
  disables it and `tools: []` clears the tools; `:capabilities` must stay
  non-empty. The secret cannot be changed or rotated. `id` is the numeric
  `"id"`. `{:error, {404, body}}` if there is no such worker,
  `{:error, {422, body}}` if the server rejects a value. Needs a key over
  every agent, else `{:error, {403, body}}`.
  """
  @spec update_serverless_worker(t(), integer() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_serverless_worker(%__MODULE__{} = client, id, opts \\ []) do
    body =
      Enum.reduce(~w(worker_id wake_url tools capabilities enabled agents)a, %{}, fn key, acc ->
        maybe_put(acc, Atom.to_string(key), Keyword.get(opts, key))
      end)

    data(patch(client, "/api/v2/serverless_workers/#{segment(id)}", body))
  end

  @doc """
  Delete a serverless worker. Returns `:ok`; `{:error, {404, body}}` if there
  is no such `id`. Needs a key over every agent, else `{:error, {403, body}}`.
  """
  @spec delete_serverless_worker(t(), integer() | String.t()) :: :ok | {:error, term()}
  def delete_serverless_worker(%__MODULE__{} = client, id),
    do: delete(client, "/api/v2/serverless_workers/#{segment(id)}")

  @doc """
  Ask Norns to wake a serverless worker now, for checking a deployment end to
  end. Returns `{:ok, %{"worker_id" => ..., "status" => "waking"}}`. The 202
  only means the wake was queued (it is sent asynchronously), not that the
  worker is up: if it connected, it appears in `list_workers/1` shortly
  after. `{:error, {404, body}}` if there is no such `id`. Needs a key over
  every agent, else `{:error, {403, body}}`.
  """
  @spec wake_serverless_worker(t(), integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def wake_serverless_worker(%__MODULE__{} = client, id),
    do: data(post(client, "/api/v2/serverless_workers/#{segment(id)}/wake", %{}))

  # --- Conversations ---

  def list_conversations(%__MODULE__{} = client, agent) do
    with {:ok, agent_id} <- resolve_agent_id(client, agent) do
      case get(client, "/api/v2/subagents/#{agent_id}/conversations") do
        {:ok, %{"data" => convos}} -> {:ok, Enum.map(convos, &ConversationResponse.from_map/1)}
        error -> error
      end
    end
  end

  def get_conversation(%__MODULE__{} = client, agent, key) do
    with {:ok, agent_id} <- resolve_agent_id(client, agent) do
      case get(client, "/api/v2/subagents/#{agent_id}/conversations/#{key}") do
        {:ok, %{"data" => convo}} -> {:ok, ConversationResponse.from_map(convo)}
        error -> error
      end
    end
  end

  def delete_conversation(%__MODULE__{} = client, agent, key) do
    with {:ok, agent_id} <- resolve_agent_id(client, agent) do
      delete(client, "/api/v2/subagents/#{agent_id}/conversations/#{key}")
    end
  end

  # --- Streaming ---

  @doc """
  Send a message and stream the run's events to a subscriber process.

  Sends the message (fire-and-forget), then starts a `NornsSdk.StreamClient`
  that joins the run's channel and forwards each event to the subscriber's
  mailbox as:

      {:norns_event, stream_pid, %NornsSdk.StreamEvent{type: type, data: data}}

  The terminal events are `"completed"`, `"error"` and `"superseded"`; the stream process stops
  after forwarding one. If the socket closes first, the subscriber receives
  `{:norns_closed, stream_pid, reason}`. Returns `{:ok, stream_pid}`.

  ## Options

    * `:subscriber` — pid to receive events (defaults to the calling process).
    * `:conversation_key` — multi-turn conversation key.

  ## Example

      {:ok, _pid} = NornsSdk.Client.stream(client, "support-bot", "Research quantum computing")

      receive do
        {:norns_event, _pid, %NornsSdk.StreamEvent{type: "completed"} = ev} ->
          IO.puts(ev.data["output"])
      end
  """
  @spec stream(t(), integer() | String.t(), String.t(), keyword()) ::
          {:ok, pid()} | {:error, term()}
  def stream(%__MODULE__{} = client, agent, content, opts \\ []) do
    subscriber = Keyword.get(opts, :subscriber, self())

    with {:ok, agent_id} <- resolve_agent_id(client, agent),
         {:ok, %{"run_id" => run_id}} <- post_message(client, agent_id, content, opts) do
      NornsSdk.StreamClient.start_link(
        base_url: client.base_url,
        api_key: client.api_key,
        agent_id: agent_id,
        run_id: run_id,
        subscriber: subscriber
      )
    end
  end

  # --- Internal ---

  defp poll_until_complete(client, run_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll_loop(client, run_id, deadline, 500)
  end

  defp poll_loop(client, run_id, deadline, interval) do
    if System.monotonic_time(:millisecond) > deadline do
      {:error, :timeout}
    else
      case get_run(client, run_id) do
        # A newer message took over (steer): wait for the run that answers.
        {:ok, %RunResponse{status: "superseded", superseded_by_run_id: next}}
        when is_integer(next) ->
          poll_loop(client, next, deadline, interval)

        # "waiting" is not terminal, but it is a stopping point: the agent is
        # parked on a question and will not progress until someone answers.
        # "superseded" with no successor is an interrupt: nothing will answer.
        {:ok, %RunResponse{status: status} = run}
        when status in ["completed", "failed", "error", "waiting", "superseded"] ->
          {:ok, run}

        {:ok, _} ->
          Process.sleep(interval)
          next_interval = min(trunc(interval * 1.5), 3_000)
          poll_loop(client, run_id, deadline, next_interval)

        error ->
          error
      end
    end
  end

  defp resolve_agent_id(_client, id) when is_integer(id), do: {:ok, id}

  defp resolve_agent_id(client, name) when is_binary(name) do
    case get_agent(client, name) do
      {:ok, %AgentResponse{id: id}} -> {:ok, id}
      {:error, _} = error -> error
    end
  end

  defp get(client, path) do
    case Req.get(client.base_url <> path, req_opts(client)) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp post(client, path, body) do
    case Req.post(client.base_url <> path, [json: body] ++ req_opts(client)) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp put(client, path, body) do
    case Req.put(client.base_url <> path, [json: body] ++ req_opts(client)) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp patch(client, path, body) do
    case Req.patch(client.base_url <> path, [json: body] ++ req_opts(client)) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp data({:ok, %{"data" => data}}), do: {:ok, data}
  defp data({:ok, other}), do: {:ok, other}
  defp data(error), do: error

  defp segment(agent), do: agent |> to_string() |> URI.encode()

  defp key_segment(name) do
    text = to_string(name)

    if text in ["", ".", ".."],
      do: raise(ArgumentError, "not a valid path segment: #{inspect(name)}")

    URI.encode(text, &URI.char_unreserved?/1)
  end

  defp req_opts(client), do: [headers: auth_headers(client)] ++ client.req_options

  defp delete(client, path) do
    case Req.delete(client.base_url <> path, req_opts(client)) do
      {:ok, %Req.Response{status: status}} when status in 200..299 -> :ok
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp auth_headers(client) do
    [{"authorization", "Bearer #{client.api_key}"}]
  end

  defp bool_param(nil), do: nil
  defp bool_param(value), do: if(value, do: "true", else: "false")

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
