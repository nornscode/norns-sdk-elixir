defmodule NornsSdk.ClientApiTest do
  use ExUnit.Case, async: true

  alias NornsSdk.{Agent, Client, MessageResult}

  # Stands in for HTTP: answers from the test's routes, a function of
  # {method, path} to {status, body}, and sends each request to the test.
  # Req runs the adapter in the calling process, so the routes ride in its
  # dictionary.
  defmodule FakeAdapter do
    def run(req) do
      body = if req.body in [nil, ""], do: nil, else: Jason.decode!(IO.iodata_to_binary(req.body))
      method = req.method |> to_string() |> String.upcase()
      path = req.url.path <> if(req.url.query, do: "?" <> req.url.query, else: "")
      send(self(), {:request, method, path, body})
      {status, resp} = Process.get(:fake_routes).({method, path})

      {req,
       Req.Response.new(
         status: status,
         headers: %{"content-type" => ["application/json"]},
         body: Jason.encode!(resp)
       )}
    end
  end

  defp client(routes) do
    Process.put(:fake_routes, routes)

    Client.new("http://norns.test",
      api_key: "nrn_test",
      req_options: [adapter: FakeAdapter, retry: false]
    )
  end

  test "send_message sends source, input_policy and origin_run_id" do
    c = client(fn _ -> {202, %{"run_id" => 100, "status" => "accepted"}} end)

    {:ok, %MessageResult{run_id: 100}} =
      Client.send_message(c, 7, "Hi", source: "web", input_policy: :steer, origin_run_id: 3)

    assert_received {:request, "POST", "/api/v2/subagents/7/messages",
                     %{
                       "content" => "Hi",
                       "source" => "web",
                       "input_policy" => "steer",
                       "origin_run_id" => 3
                     }}
  end

  test "send_message drops an origin_run_id the server refuses" do
    {:ok, calls} = Elixir.Agent.start_link(fn -> 0 end)

    c =
      client(fn _ ->
        case Elixir.Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 -> {422, %{"error" => %{"origin_run_id" => ["is in another agent"]}}}
          _ -> {202, %{"run_id" => 101}}
        end
      end)

    assert {:ok, %MessageResult{run_id: 101}} = Client.send_message(c, 7, "Hi", origin_run_id: 3)
    assert_received {:request, "POST", _, %{"origin_run_id" => 3}}
    assert_received {:request, "POST", _, %{"content" => "Hi"} = second}
    refute Map.has_key?(second, "origin_run_id")
  end

  test "wait follows a superseded run to the run that answers" do
    c =
      client(fn
        {"POST", _} ->
          {202, %{"run_id" => 100}}

        {"GET", "/api/v2/runs/100"} ->
          {200, %{"data" => run(100, "superseded", superseded_by_run_id: 101)}}

        {"GET", "/api/v2/runs/101"} ->
          {200, %{"data" => run(101, "completed", output: "Both")}}
      end)

    assert {:ok, %MessageResult{run_id: 101, status: "completed", output: "Both"}} =
             Client.send_message(c, 7, "Hi", wait: true)
  end

  test "wait stops on an interrupted run" do
    c =
      client(fn
        {"POST", _} -> {202, %{"run_id" => 100}}
        {"GET", _} -> {200, %{"data" => run(100, "superseded")}}
      end)

    assert {:ok, result} = Client.send_message(c, 7, "Hi", wait: true)
    assert MessageResult.superseded?(result)
  end

  test "list_runs filters by outcome and reads caller and outcomes" do
    c =
      client(fn {"GET", _} ->
        {200,
         %{
           "data" => [
             run(5, "completed", caller: %{"kind" => "api"}, outcomes: [%{"label" => "good"}])
           ]
         }}
      end)

    assert {:ok, [r]} = Client.list_runs(c, outcome: "good", limit: 10)
    assert_received {:request, "GET", "/api/v2/runs?limit=10&outcome=good", nil}
    assert r.caller == %{"kind" => "api"}
    assert r.outcomes == [%{"label" => "good"}]
  end

  test "record_outcome" do
    c = client(fn _ -> {201, %{"data" => %{"label" => "performed"}}} end)

    assert {:ok, %{"label" => "performed"}} =
             Client.record_outcome(c, 5, "performed", score: 4.5, key: "p-1")

    assert_received {:request, "POST", "/api/v2/runs/5/outcomes",
                     %{"label" => "performed", "score" => 4.5, "key" => "p-1"}}
  end

  test "pause, resume, spend and spend caps" do
    c =
      client(fn
        {"POST", "/api/v2/agents/pls/pause"} ->
          {200, %{"data" => %{"paused" => true}}}

        {"POST", "/api/v2/agents/pls/resume"} ->
          {200, %{"data" => %{"paused" => false}}}

        {"GET", "/api/v2/agents/pls/spend"} ->
          {200, %{"data" => %{"daily" => %{"spent_usd" => "1.5"}}}}

        {"PATCH", "/api/v2/agents/pls"} ->
          {200, %{"data" => %{"slug" => "pls"}}}
      end)

    assert {:ok, %{"paused" => true}} = Client.pause(c, "pls")
    assert {:ok, %{"paused" => false}} = Client.resume(c, "pls")
    assert {:ok, %{"daily" => %{"spent_usd" => "1.5"}}} = Client.spend(c, "pls")
    assert {:ok, _} = Client.set_spend_caps(c, "pls", daily_usd: 20, hourly_usd: nil)

    assert_received {:request, "PATCH", "/api/v2/agents/pls",
                     %{"spend_caps" => %{"daily_usd" => "20", "hourly_usd" => nil}}}
  end

  test "define pushes the whole definition with channel bindings" do
    c = client(fn _ -> {200, %{"data" => %{"version" => 4, "changed" => true}}} end)
    manager = Agent.new(name: "manager", role: :entry_point, input_policy: :steer)

    channels = [
      %{name: "slack", connection: "acme-slack", subagent: "manager", match: %{"dm" => true}}
    ]

    assert {:ok, %{"version" => 4}} = Client.define(c, "pls", [manager], channels: channels)

    assert_received {:request, "PUT", "/api/v2/agents/pls", body}

    assert body["channels"] == [
             %{
               "name" => "slack",
               "connection" => "acme-slack",
               "subagent" => "manager",
               "match" => %{"dm" => true}
             }
           ]

    assert [
             %{
               "name" => "manager",
               "role" => "entry_point",
               "model_config" => %{"input_policy" => "steer"}
             }
           ] =
             body["subagents"]
  end

  test "grants: list, create and revoke" do
    c = client(fn _ -> {200, %{"data" => %{"incoming" => [], "outgoing" => []}}} end)

    assert {:ok, %{"incoming" => []}} = Client.list_grants(c, "pls")
    assert_received {:request, "GET", "/api/v2/agents/pls/grants", nil}

    assert {:ok, _} =
             Client.create_grant(c, "pls", "sales", "support", expires_at: "2027-01-01T00:00:00Z")

    assert_received {:request, "POST", "/api/v2/agents/pls/grants",
                     %{
                       "from" => "sales",
                       "door" => "support",
                       "expires_at" => "2027-01-01T00:00:00Z"
                     }}

    assert {:ok, _} = Client.create_grant(c, "pls", "sales", "support")
    assert_received {:request, "POST", "/api/v2/agents/pls/grants", body}
    assert body == %{"from" => "sales", "door" => "support"}

    assert :ok = Client.revoke_grant(c, "pls", 9)
    assert_received {:request, "DELETE", "/api/v2/agents/pls/grants/9", nil}
  end

  test "revoke_grant returns the error of a refused request" do
    c = client(fn _ -> {404, %{"error" => "not_found"}} end)
    assert {:error, {404, %{"error" => "not_found"}}} = Client.revoke_grant(c, "pls", 9)
  end

  test "goals: list, get, create and update" do
    c = client(fn _ -> {200, %{"data" => [%{"id" => 3}]}} end)

    assert {:ok, [%{"id" => 3}]} = Client.list_goals(c, "pls")
    assert_received {:request, "GET", "/api/v2/agents/pls/goals", nil}

    assert {:ok, _} = Client.list_goals(c, "pls", status: "active,paused")
    assert_received {:request, "GET", "/api/v2/agents/pls/goals?status=active%2Cpaused", nil}

    assert {:ok, _} = Client.get_goal(c, "pls", 3)
    assert_received {:request, "GET", "/api/v2/agents/pls/goals/3", nil}

    assert {:ok, _} =
             Client.create_goal(c, "pls", "growth", "Reach 1,000", "1,000 followers",
               budget_usd: 150,
               milestones: [%{"title" => "First 100", "check" => "followers >= 100"}]
             )

    assert_received {:request, "POST", "/api/v2/agents/pls/goals", body}

    assert body == %{
             "subagent" => "growth",
             "title" => "Reach 1,000",
             "target" => "1,000 followers",
             "budget_usd" => 150,
             "milestones" => [%{"title" => "First 100", "check" => "followers >= 100"}]
           }

    assert {:ok, _} = Client.update_goal(c, "pls", 3, status: "paused", checker: "")
    assert_received {:request, "PATCH", "/api/v2/agents/pls/goals/3", body}
    assert body == %{"status" => "paused", "checker" => ""}
  end

  test "list_goal_entries sends kind, limit and before_id as query params" do
    c = client(fn _ -> {200, %{"data" => [%{"id" => 8}]}} end)

    assert {:ok, [%{"id" => 8}]} = Client.list_goal_entries(c, "pls", 3)
    assert_received {:request, "GET", "/api/v2/agents/pls/goals/3/entries", nil}

    assert {:ok, _} =
             Client.list_goal_entries(c, "pls", 3, kind: "note", limit: 10, before_id: 50)

    assert_received {:request, "GET",
                     "/api/v2/agents/pls/goals/3/entries?kind=note&limit=10&before_id=50", nil}
  end

  test "decide_milestone posts approve and an optional note" do
    c = client(fn _ -> {200, %{"data" => %{"id" => 5, "status" => "done"}}} end)

    assert {:ok, %{"status" => "done"}} = Client.decide_milestone(c, "pls", 3, 5, true)

    assert_received {:request, "POST", "/api/v2/agents/pls/goals/3/milestones/5/decide", body}
    assert body == %{"approve" => true}

    assert {:ok, _} = Client.decide_milestone(c, "pls", 3, 5, false, note: "Needs evidence")
    assert_received {:request, "POST", "/api/v2/agents/pls/goals/3/milestones/5/decide", body}
    assert body == %{"approve" => false, "note" => "Needs evidence"}
  end

  defp run(id, status, extra \\ []) do
    Map.merge(
      %{
        "id" => id,
        "status" => status,
        "subagent_id" => 7,
        "inserted_at" => "2026-12-16T00:00:00Z"
      },
      Map.new(extra, fn {k, v} -> {to_string(k), v} end)
    )
  end

  describe "agent records" do
    test "list_agent_records" do
      c = client(fn _ -> {200, %{"data" => [%{"slug" => "pls"}]}} end)
      assert {:ok, [%{"slug" => "pls"}]} = Client.list_agent_records(c)
      assert_received {:request, "GET", "/api/v2/agents", nil}
    end

    test "list_agent_records with archived: true" do
      c = client(fn _ -> {200, %{"data" => []}} end)
      assert {:ok, []} = Client.list_agent_records(c, archived: true)
      assert_received {:request, "GET", "/api/v2/agents?archived=true", nil}
    end

    test "create_agent_record sends only the given fields" do
      c = client(fn _ -> {201, %{"data" => %{"slug" => "pls"}}} end)
      assert {:ok, %{"slug" => "pls"}} = Client.create_agent_record(c, "PLS")
      assert_received {:request, "POST", "/api/v2/agents", %{"name" => "PLS"} = body}
      assert map_size(body) == 1

      Client.create_agent_record(c, "PLS", slug: "pls", workers: "own", definition_owner: "code")
      assert_received {:request, "POST", "/api/v2/agents", body}
      assert body == %{"name" => "PLS", "slug" => "pls", "workers" => "own", "definition_owner" => "code"}
    end

    test "create_agent_record surfaces a 422" do
      c = client(fn _ -> {422, %{"error" => %{"slug" => ["taken"]}}} end)
      assert {:error, {422, _}} = Client.create_agent_record(c, "PLS", slug: "pls")
    end

    test "get_agent_record" do
      c = client(fn _ -> {200, %{"data" => %{"slug" => "pls"}}} end)
      assert {:ok, %{"slug" => "pls"}} = Client.get_agent_record(c, "pls")
      assert_received {:request, "GET", "/api/v2/agents/pls", nil}
    end

    test "delete_agent_record answers :ok on 204" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_agent_record(c, "pls")
      assert_received {:request, "DELETE", "/api/v2/agents/pls", nil}
    end

    test "delete_agent_record with force: true" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_agent_record(c, "pls", force: true)
      assert_received {:request, "DELETE", "/api/v2/agents/pls?force=true", nil}
    end

    test "delete_agent_record 409 when a run is in progress" do
      c = client(fn _ -> {409, %{"error" => "a subagent has an active run"}} end)
      assert {:error, {409, %{"error" => _}}} = Client.delete_agent_record(c, "pls")
    end

    test "restore_agent_record posts an empty body and returns the map as is" do
      resp = %{"slug" => "pls", "restored" => ["helper"], "skipped" => []}
      c = client(fn _ -> {200, %{"data" => resp}} end)
      assert {:ok, ^resp} = Client.restore_agent_record(c, "pls")
      assert_received {:request, "POST", "/api/v2/agents/pls/restore", %{}}
    end

    test "restore_agent_record 403 for a creator key" do
      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.restore_agent_record(c, "pls")
    end

    test "get_agent_definition" do
      data = %{"number" => 2, "diff" => %{}, "summary" => "s", "inserted_at" => "t", "definition" => %{}}
      c = client(fn _ -> {200, %{"data" => data}} end)
      assert {:ok, ^data} = Client.get_agent_definition(c, "pls")
      assert_received {:request, "GET", "/api/v2/agents/pls/definition", nil}
    end

    test "get_agent_definition 404 when none" do
      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, %{"error" => "not found"}}} = Client.get_agent_definition(c, "pls")
    end

    test "list_agent_versions" do
      versions = [%{"number" => 1, "diff" => %{}, "summary" => "s", "inserted_at" => "t"}]
      c = client(fn _ -> {200, %{"data" => versions}} end)
      assert {:ok, ^versions} = Client.list_agent_versions(c, "my agent")
      assert_received {:request, "GET", "/api/v2/agents/my%20agent/versions", nil}
    end
  end

  describe "subagent lifecycle" do
    test "delete_subagent sends no query by default" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_subagent(c, 7)
      assert_received {:request, "DELETE", "/api/v2/subagents/7", nil}
    end

    test "delete_subagent with force: true" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_subagent(c, 7, force: true)
      assert_received {:request, "DELETE", "/api/v2/subagents/7?force=true", nil}
    end

    test "delete_subagent 409 with an active run" do
      c = client(fn _ -> {409, %{"error" => "active run"}} end)
      assert {:error, {409, %{"error" => _}}} = Client.delete_subagent(c, 7)
    end

    test "restore_subagent posts an empty body and unwraps data" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 7}}} end)
      assert {:ok, %{"id" => 7}} = Client.restore_subagent(c, 7)
      assert_received {:request, "POST", "/api/v2/subagents/7/restore", %{}}
    end

    test "restore_subagent 409 when the name is taken" do
      c = client(fn _ -> {409, %{"error" => "taken"}} end)
      assert {:error, {409, _}} = Client.restore_subagent(c, 7)
    end

    test "get_subagent_status" do
      c = client(fn _ -> {200, %{"data" => %{"status" => "stopped", "subagent_id" => 7}}} end)
      assert {:ok, %{"status" => "stopped"}} = Client.get_subagent_status(c, 7)
      assert_received {:request, "GET", "/api/v2/subagents/7/status", nil}
    end

    test "list_subagent_runs" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}, %{"id" => 2}]}} end)
      assert {:ok, [%{"id" => 1}, %{"id" => 2}]} = Client.list_subagent_runs(c, "a b")
      assert_received {:request, "GET", "/api/v2/subagents/a%20b/runs", nil}
    end
  end

  describe "run summary, retry and fork" do
    test "get_run_summary unwraps data" do
      c = client(fn _ -> {200, %{"data" => %{"steps" => 3}}} end)
      assert {:ok, %{"steps" => 3}} = Client.get_run_summary(c, 5)
      assert_received {:request, "GET", "/api/v2/runs/5/summary", nil}
    end

    test "retry_run returns the accepted body" do
      c = client(fn _ -> {202, %{"status" => "accepted", "run_id" => 9}} end)
      assert {:ok, %{"status" => "accepted", "run_id" => 9}} = Client.retry_run(c, 5)
      assert_received {:request, "POST", "/api/v2/runs/5/retry", %{}}
    end

    test "retry_run 409 and 422" do
      c = client(fn _ -> {409, %{"error" => "run is still in progress"}} end)
      assert {:error, {409, _}} = Client.retry_run(c, 5)
      c = client(fn _ -> {422, %{"error" => "no user_message"}} end)
      assert {:error, {422, _}} = Client.retry_run(c, 5)
    end

    test "fork_run with no options posts an empty body" do
      resp = %{"status" => "accepted", "run_id" => 9, "subagent_id" => 3, "data" => %{"id" => 9}}
      c = client(fn _ -> {201, resp} end)
      assert {:ok, ^resp} = Client.fork_run(c, 5)
      assert_received {:request, "POST", "/api/v2/runs/5/fork", %{}}
    end

    test "fork_run sends only the options given" do
      c = client(fn _ -> {201, %{"status" => "accepted", "run_id" => 9}} end)

      assert {:ok, %{"run_id" => 9}} =
               Client.fork_run(c, 5, step: 2, message: "again", model: "m")

      assert_received {:request, "POST", "/api/v2/runs/5/fork",
                       %{"step" => 2, "message" => "again", "model" => "m"} = body}

      refute Map.has_key?(body, "system_prompt")
    end

    test "fork_run 422" do
      c = client(fn _ -> {422, %{"error" => "bad step"}} end)
      assert {:error, {422, %{"error" => "bad step"}}} = Client.fork_run(c, 5, step: 99)
    end
  end

  describe "tools" do
    test "list_tools returns the whole body, meta included" do
      body = %{"data" => [], "meta" => %{"workers_connected" => 0, "llm_available" => false}}
      c = client(fn _ -> {200, body} end)
      assert {:ok, ^body} = Client.list_tools(c)
      assert_received {:request, "GET", "/api/v2/tools", nil}
    end

    test "tools_health with nothing given hits the bare path" do
      body = %{"data" => [%{"name" => "t"}], "meta" => %{"days" => 7}}
      c = client(fn _ -> {200, body} end)
      assert {:ok, ^body} = Client.tools_health(c)
      assert_received {:request, "GET", "/api/v2/tools/health", nil}
    end

    test "tools_health sends days and subagent_id when given" do
      c = client(fn _ -> {200, %{"data" => [], "meta" => %{"days" => 30}}} end)

      assert {:ok, %{"meta" => %{"days" => 30}}} =
               Client.tools_health(c, days: 30, subagent_id: 4)

      assert_received {:request, "GET", "/api/v2/tools/health?days=30&subagent_id=4", nil}
    end

    test "tools_health with only subagent_id" do
      c = client(fn _ -> {200, %{"data" => [], "meta" => %{"days" => 7}}} end)
      assert {:ok, _} = Client.tools_health(c, subagent_id: 4)
      assert_received {:request, "GET", "/api/v2/tools/health?subagent_id=4", nil}
    end
  end

  describe "connectors and connections" do
    test "list_connectors" do
      c = client(fn _ -> {200, %{"data" => [%{"name" => "slack"}]}} end)
      assert {:ok, [%{"name" => "slack"}]} = Client.list_connectors(c)
      assert_received {:request, "GET", "/api/v2/connectors", nil}
    end

    test "create_connection with only the required args sends just those" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 1}}} end)
      assert {:ok, %{"id" => 1}} = Client.create_connection(c, "ops", "slack")
      assert_received {:request, "POST", "/api/v2/connections", body}
      assert body == %{"name" => "ops", "connector" => "slack"}
    end

    test "create_connection sends the options given" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 1}}} end)

      assert {:ok, _} =
               Client.create_connection(c, "ops", "slack",
                 config: %{"a" => 1},
                 enabled: false,
                 hosted: true,
                 secrets: %{"token" => "x"},
                 agent: "pls"
               )

      assert_received {:request, "POST", "/api/v2/connections", body}

      assert body == %{
               "name" => "ops",
               "connector" => "slack",
               "config" => %{"a" => 1},
               "enabled" => false,
               "hosted" => true,
               "secrets" => %{"token" => "x"},
               "agent" => "pls"
             }
    end

    test "list_connections" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_connections(c)
      assert_received {:request, "GET", "/api/v2/connections", nil}
    end

    test "get_connection" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5, "bindings" => []}}} end)
      assert {:ok, %{"id" => 5}} = Client.get_connection(c, 5)
      assert_received {:request, "GET", "/api/v2/connections/5", nil}
    end

    test "update_connection without :agent sends no agent key" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5}}} end)
      assert {:ok, _} = Client.update_connection(c, 5, enabled: false, name: "new")
      assert_received {:request, "PATCH", "/api/v2/connections/5", body}
      assert body == %{"enabled" => false, "name" => "new"}
      refute Map.has_key?(body, "agent")
    end

    test "update_connection with agent: nil sends agent null" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5}}} end)
      assert {:ok, _} = Client.update_connection(c, 5, agent: nil)
      assert_received {:request, "PATCH", "/api/v2/connections/5", body}
      assert body == %{"agent" => nil}
    end

    test "update_connection with an agent and the other options" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5}}} end)

      assert {:ok, _} =
               Client.update_connection(c, "5",
                 agent: "pls",
                 config: %{"k" => "v"},
                 hosted: false,
                 secrets: %{"token" => "y"}
               )

      assert_received {:request, "PATCH", "/api/v2/connections/5", body}

      assert body == %{
               "agent" => "pls",
               "config" => %{"k" => "v"},
               "hosted" => false,
               "secrets" => %{"token" => "y"}
             }
    end

    test "delete_connection returns :ok" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_connection(c, 5)
      assert_received {:request, "DELETE", "/api/v2/connections/5", nil}
    end

    test "list_connection_messages without and with :limit" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_connection_messages(c, 5)
      assert_received {:request, "GET", "/api/v2/connections/5/messages", nil}

      assert {:ok, _} = Client.list_connection_messages(c, 5, limit: 200)
      assert_received {:request, "GET", "/api/v2/connections/5/messages?limit=200", nil}
    end

    test "create_connection_route with only the subagent" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 9}}} end)
      assert {:ok, %{"id" => 9}} = Client.create_connection_route(c, 5, "support")
      assert_received {:request, "POST", "/api/v2/connections/5/routes", body}
      assert body == %{"subagent" => "support"}
    end

    test "create_connection_route sends agent, match and conversation when given" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 9}}} end)
      match = %{"dm" => true, "chats" => ["C1"]}

      assert {:ok, _} =
               Client.create_connection_route(c, 5, "support",
                 agent: "pls",
                 match: match,
                 conversation: "thread"
               )

      assert_received {:request, "POST", "/api/v2/connections/5/routes", body}

      assert body == %{
               "subagent" => "support",
               "agent" => "pls",
               "match" => match,
               "conversation" => "thread"
             }
    end

    test "create_connection_route 422 for a bad subagent" do
      c = client(fn _ -> {422, %{"error" => %{"subagent" => ["is not a live subagent"]}}} end)

      assert {:error, {422, %{"error" => %{"subagent" => _}}}} =
               Client.create_connection_route(c, 5, "nope")
    end

    test "delete_connection_route returns :ok" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_connection_route(c, 5, 9)
      assert_received {:request, "DELETE", "/api/v2/connections/5/routes/9", nil}
    end
  end

  describe "OAuth providers, grants and credentials" do
    test "create_oauth_provider with no options sends an empty body" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 1}}} end)
      assert {:ok, %{"id" => 1}} = Client.create_oauth_provider(c)
      assert_received {:request, "POST", "/api/v2/oauth/providers", body}
      assert body == %{}
    end

    test "create_oauth_provider sends the options given, secret included" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 1, "client_secret_set" => true}}} end)

      assert {:ok, %{"client_secret_set" => true}} =
               Client.create_oauth_provider(c,
                 name: "gh",
                 preset: "github",
                 authorize_url: "https://a.test/auth",
                 token_url: "https://a.test/token",
                 userinfo_url: "https://a.test/me",
                 client_id: "cid",
                 client_secret: "s3",
                 scopes: ["repo"],
                 auth_params: %{"prompt" => "consent"},
                 agent: "pls"
               )

      assert_received {:request, "POST", "/api/v2/oauth/providers", body}

      assert body == %{
               "name" => "gh",
               "preset" => "github",
               "authorize_url" => "https://a.test/auth",
               "token_url" => "https://a.test/token",
               "userinfo_url" => "https://a.test/me",
               "client_id" => "cid",
               "client_secret" => "s3",
               "scopes" => ["repo"],
               "auth_params" => %{"prompt" => "consent"},
               "agent" => "pls"
             }
    end

    test "create_oauth_provider leaves out nil options and returns a 422" do
      c = client(fn _ -> {422, %{"error" => %{"preset" => ["is invalid"]}}} end)

      assert {:error, {422, %{"error" => %{"preset" => _}}}} =
               Client.create_oauth_provider(c, preset: "nope", agent: nil)

      assert_received {:request, "POST", "/api/v2/oauth/providers", body}
      assert body == %{"preset" => "nope"}
    end

    test "list_oauth_providers" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_oauth_providers(c)
      assert_received {:request, "GET", "/api/v2/oauth/providers", nil}
    end

    test "get_oauth_provider encodes the id and returns a 404" do
      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.get_oauth_provider(c, "my id")
      assert_received {:request, "GET", "/api/v2/oauth/providers/my%20id", nil}

      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.get_oauth_provider(c, 3)
      assert_received {:request, "GET", "/api/v2/oauth/providers/3", nil}
    end

    test "update_oauth_provider without options sends an empty body" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.update_oauth_provider(c, 3)
      assert_received {:request, "PATCH", "/api/v2/oauth/providers/3", body}
      assert body == %{}
    end

    test "update_oauth_provider sends only the options given" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)

      assert {:ok, _} =
               Client.update_oauth_provider(c, "a b",
                 name: "n",
                 authorize_url: "https://a.test/auth",
                 token_url: "https://a.test/token",
                 client_id: "cid",
                 client_secret: "new",
                 scopes: [],
                 auth_params: %{}
               )

      assert_received {:request, "PATCH", "/api/v2/oauth/providers/a%20b", body}

      assert body == %{
               "name" => "n",
               "authorize_url" => "https://a.test/auth",
               "token_url" => "https://a.test/token",
               "client_id" => "cid",
               "client_secret" => "new",
               "scopes" => [],
               "auth_params" => %{}
             }
    end

    test "update_oauth_provider sends userinfo_url null only when the option is passed" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)

      assert {:ok, _} = Client.update_oauth_provider(c, 3, name: "n")
      assert_received {:request, "PATCH", "/api/v2/oauth/providers/3", body}
      assert body == %{"name" => "n"}

      assert {:ok, _} = Client.update_oauth_provider(c, 3, userinfo_url: nil)
      assert_received {:request, "PATCH", "/api/v2/oauth/providers/3", body}
      assert body == %{"userinfo_url" => nil}

      assert {:ok, _} = Client.update_oauth_provider(c, 3, userinfo_url: "https://a.test/me")
      assert_received {:request, "PATCH", "/api/v2/oauth/providers/3", body}
      assert body == %{"userinfo_url" => "https://a.test/me"}
    end

    test "delete_oauth_provider returns :ok or the error" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_oauth_provider(c, "a b")
      assert_received {:request, "DELETE", "/api/v2/oauth/providers/a%20b", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_oauth_provider(c, 9)
    end

    test "list_oauth_grants" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 5}]}} end)
      assert {:ok, [%{"id" => 5}]} = Client.list_oauth_grants(c)
      assert_received {:request, "GET", "/api/v2/oauth/grants", nil}
    end

    test "delete_oauth_grant returns :ok or the error" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_oauth_grant(c, 5)
      assert_received {:request, "DELETE", "/api/v2/oauth/grants/5", nil}

      assert :ok = Client.delete_oauth_grant(c, "a b")
      assert_received {:request, "DELETE", "/api/v2/oauth/grants/a%20b", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_oauth_grant(c, 9)
    end

    test "create_credential with only the name sends just that" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 1}}} end)
      assert {:ok, %{"id" => 1}} = Client.create_credential(c, "stripe")
      assert_received {:request, "POST", "/api/v2/credentials", body}
      assert body == %{"name" => "stripe"}
    end

    test "create_credential sends the options given, secret included" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 1, "secret_set" => true}}} end)

      assert {:ok, %{"secret_set" => true}} =
               Client.create_credential(c, "gh",
                 hosts: ["api.github.com"],
                 oauth_provider: "github",
                 kind: "github_app",
                 app_id: "123",
                 secret: "pem",
                 agent: 7
               )

      assert_received {:request, "POST", "/api/v2/credentials", body}

      assert body == %{
               "name" => "gh",
               "hosts" => ["api.github.com"],
               "oauth_provider" => "github",
               "kind" => "github_app",
               "app_id" => "123",
               "secret" => "pem",
               "agent" => 7
             }
    end

    test "create_credential returns a 422" do
      c = client(fn _ -> {422, %{"error" => %{"hosts" => ["can't be blank"]}}} end)
      assert {:error, {422, %{"error" => %{"hosts" => _}}}} = Client.create_credential(c, "x")
    end

    test "list_credentials" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_credentials(c)
      assert_received {:request, "GET", "/api/v2/credentials", nil}
    end

    test "get_credential encodes the id and returns a 404" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.get_credential(c, 3)
      assert_received {:request, "GET", "/api/v2/credentials/3", nil}

      assert {:ok, _} = Client.get_credential(c, "a b")
      assert_received {:request, "GET", "/api/v2/credentials/a%20b", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.get_credential(c, 9)
    end

    test "update_credential sends only the options given" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.update_credential(c, 3)
      assert_received {:request, "PATCH", "/api/v2/credentials/3", body}
      assert body == %{}

      assert {:ok, _} = Client.update_credential(c, "a b", secret: "rotated", app_id: nil)
      assert_received {:request, "PATCH", "/api/v2/credentials/a%20b", body}
      assert body == %{"secret" => "rotated"}

      assert {:ok, _} = Client.update_credential(c, 3, hosts: ["a.com"], app_id: "9", secret: "s")
      assert_received {:request, "PATCH", "/api/v2/credentials/3", body}
      assert body == %{"hosts" => ["a.com"], "app_id" => "9", "secret" => "s"}
    end

    test "delete_credential returns :ok or the error" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_credential(c, 3)
      assert_received {:request, "DELETE", "/api/v2/credentials/3", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_credential(c, 9)
    end

    test "stand_ins sends agent and credentials, and person only when given" do
      body = %{"person" => "alice", "stand_ins" => %{"stripe" => "nst_1"}, "agent_id" => 4, "expires_in" => 300}
      c = client(fn _ -> {200, %{"data" => body}} end)

      assert {:ok, ^body} = Client.stand_ins(c, "support", ["stripe"])
      assert_received {:request, "POST", "/api/v2/credentials/stand-ins", sent}
      assert sent == %{"agent" => "support", "credentials" => ["stripe"]}

      assert {:ok, _} = Client.stand_ins(c, 4, ["stripe", "gh"], person: "alice")
      assert_received {:request, "POST", "/api/v2/credentials/stand-ins", sent}
      assert sent == %{"agent" => 4, "credentials" => ["stripe", "gh"], "person" => "alice"}

      assert {:ok, _} = Client.stand_ins(c, 4, ["stripe"], person: nil)
      assert_received {:request, "POST", "/api/v2/credentials/stand-ins", sent}
      assert sent == %{"agent" => 4, "credentials" => ["stripe"]}

      c = client(fn _ -> {422, %{"error" => %{"credentials" => ["no owner"]}}} end)
      assert {:error, {422, _}} = Client.stand_ins(c, 4, ["stripe"])
    end
  end

  describe "run webhooks" do
    test "create_run_webhook sends only the options given" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 1, "secret" => "whsec_1"}}} end)
      assert {:ok, %{"secret" => "whsec_1"}} = Client.create_run_webhook(c, "https://x.test/h")
      assert_received {:request, "POST", "/api/v2/run_webhooks", body}
      assert body == %{"url" => "https://x.test/h"}

      assert {:ok, _} =
               Client.create_run_webhook(c, "https://x.test/h",
                 events: ["run.failed"],
                 enabled: false,
                 agent: "support"
               )

      assert_received {:request, "POST", "/api/v2/run_webhooks", body}

      assert body == %{
               "url" => "https://x.test/h",
               "events" => ["run.failed"],
               "enabled" => false,
               "agent" => "support"
             }
    end

    test "list_run_webhooks" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_run_webhooks(c)
      assert_received {:request, "GET", "/api/v2/run_webhooks", nil}
    end

    test "get_run_webhook encodes the id and returns a 404" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.get_run_webhook(c, 3)
      assert_received {:request, "GET", "/api/v2/run_webhooks/3", nil}

      assert {:ok, _} = Client.get_run_webhook(c, "a b")
      assert_received {:request, "GET", "/api/v2/run_webhooks/a%20b", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.get_run_webhook(c, 9)
    end

    test "update_run_webhook sends only the options given" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.update_run_webhook(c, 3)
      assert_received {:request, "PATCH", "/api/v2/run_webhooks/3", body}
      assert body == %{}

      assert {:ok, _} = Client.update_run_webhook(c, "a b", enabled: false, url: nil)
      assert_received {:request, "PATCH", "/api/v2/run_webhooks/a%20b", body}
      assert body == %{"enabled" => false}

      assert {:ok, _} = Client.update_run_webhook(c, 3, url: "https://y.test", events: ["run.waiting"])
      assert_received {:request, "PATCH", "/api/v2/run_webhooks/3", body}
      assert body == %{"url" => "https://y.test", "events" => ["run.waiting"]}
    end

    test "delete_run_webhook returns :ok or the error" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_run_webhook(c, 3)
      assert_received {:request, "DELETE", "/api/v2/run_webhooks/3", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_run_webhook(c, 9)
    end

    test "test_run_webhook returns the result for 200 and 502, an error otherwise" do
      c = client(fn _ -> {200, %{"data" => %{"status" => "delivered"}}} end)
      assert {:ok, %{"status" => "delivered"}} = Client.test_run_webhook(c, 3)
      assert_received {:request, "POST", "/api/v2/run_webhooks/3/test", _}

      rejected = %{"status" => "rejected", "http_status" => 500}
      c = client(fn _ -> {502, %{"data" => rejected}} end)
      assert {:ok, ^rejected} = Client.test_run_webhook(c, "a b")
      assert_received {:request, "POST", "/api/v2/run_webhooks/a%20b/test", _}

      unreachable = %{"status" => "unreachable", "error" => "econnrefused"}
      c = client(fn _ -> {502, %{"data" => unreachable}} end)
      assert {:ok, ^unreachable} = Client.test_run_webhook(c, 3)

      c = client(fn _ -> {502, %{"error" => "bad gateway"}} end)
      assert {:error, {502, _}} = Client.test_run_webhook(c, 3)

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.test_run_webhook(c, 9)
    end
  end

  describe "triggers" do
    test "create_trigger sends only the options given" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 1}}} end)
      assert {:ok, %{"id" => 1}} = Client.create_trigger(c, 7, "daily", "Do it")
      assert_received {:request, "POST", "/api/v2/triggers", body}
      assert body == %{"subagent_id" => 7, "name" => "daily", "message" => "Do it"}

      assert {:ok, _} =
               Client.create_trigger(c, 7, "daily", "Do it",
                 kind: "schedule",
                 cron: "0 9 * * 1",
                 timezone: "UTC",
                 enabled: false,
                 conversation_key: "k",
                 post_to: %{"connection" => "slack", "chat" => "ops"}
               )

      assert_received {:request, "POST", "/api/v2/triggers", body}

      assert body == %{
               "subagent_id" => 7,
               "name" => "daily",
               "message" => "Do it",
               "kind" => "schedule",
               "cron" => "0 9 * * 1",
               "timezone" => "UTC",
               "enabled" => false,
               "conversation_key" => "k",
               "post_to" => %{"connection" => "slack", "chat" => "ops"}
             }

      assert {:ok, _} =
               Client.create_trigger(c, 7, "e", "m", kind: "event", event: "a.b", event_filter: %{"x" => 1})

      assert_received {:request, "POST", "/api/v2/triggers", body}
      assert body["event"] == "a.b" and body["event_filter"] == %{"x" => 1}

      assert {:ok, _} = Client.create_trigger(c, 7, "o", "m", kind: "once", fire_at: "2030-01-01T00:00:00Z")
      assert_received {:request, "POST", "/api/v2/triggers", body}
      assert body["fire_at"] == "2030-01-01T00:00:00Z"
    end

    test "create_trigger returns a 422" do
      c = client(fn _ -> {422, %{"error" => %{"cron" => ["is required"]}}} end)
      assert {:error, {422, %{"error" => _}}} = Client.create_trigger(c, 7, "daily", "Do it")
    end

    test "list_triggers sends subagent_id only when given" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_triggers(c)
      assert_received {:request, "GET", "/api/v2/triggers", nil}

      assert {:ok, _} = Client.list_triggers(c, subagent_id: 7)
      assert_received {:request, "GET", "/api/v2/triggers?subagent_id=7", nil}
    end

    test "get_trigger encodes the id and returns a 404" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.get_trigger(c, 3)
      assert_received {:request, "GET", "/api/v2/triggers/3", nil}

      assert {:ok, _} = Client.get_trigger(c, "a b%")
      assert_received {:request, "GET", "/api/v2/triggers/a%20b%25", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.get_trigger(c, 9)
    end

    test "update_trigger sends only the options given" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.update_trigger(c, 3)
      assert_received {:request, "PATCH", "/api/v2/triggers/3", body}
      assert body == %{}

      assert {:ok, _} = Client.update_trigger(c, "a b", enabled: false, name: nil, message: "hi")
      assert_received {:request, "PATCH", "/api/v2/triggers/a%20b", body}
      assert body == %{"enabled" => false, "message" => "hi"}

      assert {:ok, _} =
               Client.update_trigger(c, 3,
                 kind: "event",
                 timezone: "UTC",
                 event_filter: %{"a" => 1},
                 event: "x.y",
                 cron: "* * * * *",
                 conversation_key: "k",
                 fire_at: "2030-01-01T00:00:00Z",
                 post_to: %{"connection" => 1, "chat" => 2}
               )

      assert_received {:request, "PATCH", "/api/v2/triggers/3", body}
      assert map_size(body) == 8
      assert body["event"] == "x.y" and body["post_to"] == %{"connection" => 1, "chat" => 2}
    end

    test "update_trigger sends null for a clearable key given as nil, and omits it otherwise" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)

      assert {:ok, _} =
               Client.update_trigger(c, 3,
                 cron: nil,
                 event: nil,
                 conversation_key: nil,
                 fire_at: nil,
                 post_to: nil
               )

      assert_received {:request, "PATCH", "/api/v2/triggers/3", body}

      assert body == %{
               "cron" => nil,
               "event" => nil,
               "conversation_key" => nil,
               "fire_at" => nil,
               "post_to" => nil
             }

      assert {:ok, _} = Client.update_trigger(c, 3, post_to: nil)
      assert_received {:request, "PATCH", "/api/v2/triggers/3", body}
      assert body == %{"post_to" => nil}
      refute Map.has_key?(body, "cron")
    end

    test "update_trigger returns a 422" do
      c = client(fn _ -> {422, %{"error" => %{"cron" => ["is required"]}}} end)
      assert {:error, {422, _}} = Client.update_trigger(c, 3, kind: "schedule")
    end

    test "delete_trigger returns :ok or the error" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_trigger(c, "a b")
      assert_received {:request, "DELETE", "/api/v2/triggers/a%20b", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_trigger(c, 9)
    end

    test "fire_trigger returns the whole unwrapped body" do
      c = client(fn _ -> {202, %{"status" => "accepted", "run_id" => 42}} end)
      assert {:ok, %{"status" => "accepted", "run_id" => 42}} = Client.fire_trigger(c, 3)
      assert_received {:request, "POST", "/api/v2/triggers/3/fire", %{}}

      assert {:ok, _} = Client.fire_trigger(c, "a b")
      assert_received {:request, "POST", "/api/v2/triggers/a%20b/fire", %{}}
    end

    test "fire_trigger returns a 409 when busy and a 404" do
      c = client(fn _ -> {409, %{"error" => "agent is busy"}} end)
      assert {:error, {409, %{"error" => "agent is busy"}}} = Client.fire_trigger(c, 3)

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.fire_trigger(c, 9)
    end
  end

  describe "events" do
    test "send_event sends the payload only when given and returns the plain body" do
      answer = %{"status" => "accepted", "event" => "deploy.done", "fired" => [1], "skipped" => []}
      c = client(fn _ -> {202, answer} end)

      assert {:ok, ^answer} = Client.send_event(c, "deploy.done")
      assert_received {:request, "POST", "/api/v2/events", body}
      assert body == %{"event" => "deploy.done"}

      assert {:ok, ^answer} = Client.send_event(c, "deploy.done", payload: %{"env" => "prod"})
      assert_received {:request, "POST", "/api/v2/events", body}
      assert body == %{"event" => "deploy.done", "payload" => %{"env" => "prod"}}
    end

    test "send_event returns a 422" do
      c = client(fn _ -> {422, %{"error" => %{"event" => ["is required"]}}} end)
      assert {:error, {422, %{"error" => _}}} = Client.send_event(c, "Bad Name")
    end

    test "list_events sends no query by default and unwraps data" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1, "event" => "deploy.done"}]}} end)
      assert {:ok, [%{"id" => 1, "event" => "deploy.done"}]} = Client.list_events(c)
      assert_received {:request, "GET", "/api/v2/events", nil}
    end

    test "list_events sends event and limit only when given, encoded" do
      c = client(fn _ -> {200, %{"data" => []}} end)

      assert {:ok, []} = Client.list_events(c, event: "deploy.done", limit: 5)
      assert_received {:request, "GET", "/api/v2/events?event=deploy.done&limit=5", nil}

      assert {:ok, []} = Client.list_events(c, limit: 200)
      assert_received {:request, "GET", "/api/v2/events?limit=200", nil}

      assert {:ok, []} = Client.list_events(c, event: "a b&c")
      assert_received {:request, "GET", "/api/v2/events?event=a+b%26c", nil}
    end

    test "list_events returns an error" do
      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, %{"error" => "forbidden"}}} = Client.list_events(c)
    end
  end

  describe "hooks" do
    test "create_hook sends only the options given, never a token" do
      hook = %{"id" => 1, "token" => "tok", "path" => "/hooks/tok"}
      c = client(fn _ -> {201, %{"data" => hook}} end)

      assert {:ok, %{"token" => "tok", "path" => "/hooks/tok"}} = Client.create_hook(c, 7, "gh")
      assert_received {:request, "POST", "/api/v2/hooks", body}
      assert body == %{"subagent_id" => 7, "name" => "gh"}
      refute Map.has_key?(body, "token")

      assert {:ok, _} =
               Client.create_hook(c, 7, "gh",
                 message_path: "a.b",
                 conversation_key_path: "c",
                 signature_type: "github",
                 signing_secret: "s3",
                 enabled: false
               )

      assert_received {:request, "POST", "/api/v2/hooks", body}

      assert body == %{
               "subagent_id" => 7,
               "name" => "gh",
               "message_path" => "a.b",
               "conversation_key_path" => "c",
               "signature_type" => "github",
               "signing_secret" => "s3",
               "enabled" => false
             }
    end

    test "create_hook returns a 422" do
      c = client(fn _ -> {422, %{"error" => %{"signing_secret" => ["is required"]}}} end)
      assert {:error, {422, _}} = Client.create_hook(c, 7, "gh", signature_type: "stripe")
    end

    test "list_hooks" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_hooks(c)
      assert_received {:request, "GET", "/api/v2/hooks", nil}
    end

    test "get_hook encodes the id and returns a 404" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3, "token" => "t"}}} end)
      assert {:ok, %{"token" => "t"}} = Client.get_hook(c, 3)
      assert_received {:request, "GET", "/api/v2/hooks/3", nil}

      assert {:ok, _} = Client.get_hook(c, "a b%")
      assert_received {:request, "GET", "/api/v2/hooks/a%20b%25", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.get_hook(c, 9)
    end

    test "update_hook sends only the options given" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, %{"id" => 3}} = Client.update_hook(c, 3)
      assert_received {:request, "PATCH", "/api/v2/hooks/3", body}
      assert body == %{}

      assert {:ok, _} = Client.update_hook(c, "a b", enabled: false, name: nil)
      assert_received {:request, "PATCH", "/api/v2/hooks/a%20b", body}
      assert body == %{"enabled" => false}

      assert {:ok, _} =
               Client.update_hook(c, 3,
                 name: "n",
                 message_path: "m",
                 conversation_key_path: "k",
                 signature_type: "slack",
                 signing_secret: "s"
               )

      assert_received {:request, "PATCH", "/api/v2/hooks/3", body}

      assert body == %{
               "name" => "n",
               "message_path" => "m",
               "conversation_key_path" => "k",
               "signature_type" => "slack",
               "signing_secret" => "s"
             }
    end

    test "update_hook sends null for a clearable key given as nil, and omits it otherwise" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 3}}} end)
      assert {:ok, _} = Client.update_hook(c, 3, message_path: nil, conversation_key_path: nil)
      assert_received {:request, "PATCH", "/api/v2/hooks/3", body}
      assert body == %{"message_path" => nil, "conversation_key_path" => nil}

      assert {:ok, _} = Client.update_hook(c, 3, message_path: nil)
      assert_received {:request, "PATCH", "/api/v2/hooks/3", body}
      assert body == %{"message_path" => nil}
    end

    test "update_hook returns a 422" do
      c = client(fn _ -> {422, %{"error" => %{"signing_secret" => ["is required"]}}} end)
      assert {:error, {422, _}} = Client.update_hook(c, 3, signature_type: "github")
    end

    test "delete_hook returns :ok or the error" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_hook(c, "a b")
      assert_received {:request, "DELETE", "/api/v2/hooks/a%20b", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_hook(c, 9)
    end
  end

  describe "sessions, keys and workers" do
    test "list_sessions sends no query by default and unwraps data" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_sessions(c)
      assert_received {:request, "GET", "/api/v2/sessions", nil}
    end

    test "list_sessions sends each option given, booleans as strings" do
      c = client(fn _ -> {200, %{"data" => []}} end)
      assert {:ok, []} = Client.list_sessions(c, limit: 5, archived: true, subagents: false)
      assert_received {:request, "GET", "/api/v2/sessions?limit=5&archived=true&subagents=false", nil}

      assert {:ok, []} = Client.list_sessions(c, archived: false)
      assert_received {:request, "GET", "/api/v2/sessions?archived=false", nil}
    end

    test "get_session returns the session and encodes the id" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 4, "messages" => [], "runs" => []}}} end)
      assert {:ok, %{"id" => 4, "messages" => [], "runs" => []}} = Client.get_session(c, "a b")
      assert_received {:request, "GET", "/api/v2/sessions/a%20b", nil}
    end

    test "get_session and list_sessions pass errors through" do
      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, %{"error" => "not found"}}} = Client.get_session(c, 9)

      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.list_sessions(c)
    end

    test "update_session sends the title, also nil and empty" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 4, "title" => "x"}}} end)
      assert {:ok, %{"id" => 4}} = Client.update_session(c, 4, title: "x")
      assert_received {:request, "PATCH", "/api/v2/sessions/4", %{"title" => "x"}}

      assert {:ok, _} = Client.update_session(c, 4, title: nil)
      assert_received {:request, "PATCH", "/api/v2/sessions/4", body}
      assert body == %{"title" => nil}

      assert {:ok, _} = Client.update_session(c, 4, title: "")
      assert_received {:request, "PATCH", "/api/v2/sessions/4", %{"title" => ""}}
    end

    test "update_session without title sends no title key" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 4}}} end)
      assert {:ok, _} = Client.update_session(c, 4, [])
      assert_received {:request, "PATCH", "/api/v2/sessions/4", body}
      refute Map.has_key?(body || %{}, "title")
    end

    test "update_session returns a 404" do
      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.update_session(c, 4, title: "x")
    end

    test "delete_session archives, with and without force" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_session(c, 4)
      assert_received {:request, "DELETE", "/api/v2/sessions/4", nil}

      assert :ok = Client.delete_session(c, 4, force: true)
      assert_received {:request, "DELETE", "/api/v2/sessions/4?force=true", nil}

      assert :ok = Client.delete_session(c, 4, force: false)
      assert_received {:request, "DELETE", "/api/v2/sessions/4?force=false", nil}
    end

    test "delete_session passes a 409 and a 404 through" do
      c = client(fn _ -> {409, %{"error" => "session has an active run"}} end)
      assert {:error, {409, %{"error" => "session has an active run"}}} = Client.delete_session(c, 4)

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_session(c, 4)
    end

    test "restore_session posts an empty body and returns the session" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 4, "archived_at" => nil}}} end)
      assert {:ok, %{"id" => 4, "archived_at" => nil}} = Client.restore_session(c, 4)
      assert_received {:request, "POST", "/api/v2/sessions/4/restore", body}
      assert body == %{}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.restore_session(c, 4)
    end

    test "create_key sends an api scope and returns the token" do
      c =
        client(fn _ ->
          {201, %{"data" => %{"name" => "ci", "scope" => %{}, "token" => "nrn_secret"}}}
        end)

      assert {:ok, %{"name" => "ci", "token" => "nrn_secret"}} =
               Client.create_key(c, "ci", %{kind: "api", agents: [1, "bot"], acts_for_people: true})

      assert_received {:request, "POST", "/api/v2/keys", body}

      assert body == %{
               "name" => "ci",
               "scope" => %{"kind" => "api", "agents" => [1, "bot"], "acts_for_people" => true}
             }
    end

    test "create_key sends a worker scope, from a keyword list or string keys" do
      c = client(fn _ -> {201, %{"data" => %{"name" => "w", "token" => "t"}}} end)

      assert {:ok, _} =
               Client.create_key(c, "w", kind: "worker", gard_id: 3, capabilities: ["llm", "tools"])

      assert_received {:request, "POST", "/api/v2/keys", body}

      assert body == %{
               "name" => "w",
               "scope" => %{"kind" => "worker", "gard_id" => 3, "capabilities" => ["llm", "tools"]}
             }

      assert {:ok, _} = Client.create_key(c, "a", %{"kind" => "api", "agents" => "all"})
      assert_received {:request, "POST", "/api/v2/keys", body}
      assert body == %{"name" => "a", "scope" => %{"kind" => "api", "agents" => "all"}}
    end

    test "create_key passes a 422 and a 403 through" do
      c = client(fn _ -> {422, %{"error" => %{"name" => ["has already been taken"]}}} end)
      assert {:error, {422, _}} = Client.create_key(c, "ci", %{kind: "api", agents: "all"})

      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.create_key(c, "ci", %{kind: "api", agents: "all"})
    end

    test "list_keys unwraps data" do
      c = client(fn _ -> {200, %{"data" => [%{"name" => "ci"}]}} end)
      assert {:ok, [%{"name" => "ci"}]} = Client.list_keys(c)
      assert_received {:request, "GET", "/api/v2/keys", nil}

      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.list_keys(c)
    end

    test "delete_key encodes the name and returns :ok" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_key(c, "my key/1")
      assert_received {:request, "DELETE", "/api/v2/keys/my%20key%2F1", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_key(c, "nope")
    end

    test "delete_key refuses names that are not one path segment" do
      c = client(fn _ -> {204, nil} end)
      assert_raise ArgumentError, fn -> Client.delete_key(c, "..") end
      assert_raise ArgumentError, fn -> Client.delete_key(c, ".") end
      assert_raise ArgumentError, fn -> Client.delete_key(c, "") end
      refute_received {:request, _, _, _}
    end

    test "rotate_key posts to the named route and returns the new token" do
      c = client(fn _ -> {200, %{"data" => %{"name" => "ci", "token" => "nrn_new"}}} end)
      assert {:ok, %{"name" => "ci", "token" => "nrn_new"}} = Client.rotate_key(c, "my key/1")
      assert_received {:request, "POST", "/api/v2/keys/my%20key%2F1/rotate", body}
      assert body == %{}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.rotate_key(c, "nope")
      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.rotate_key(c, "ci")
      assert_raise ArgumentError, fn -> Client.rotate_key(c, "..") end
    end

    test "create_creator_key sends the name and returns the token" do
      scope = %{"kind" => "api", "agents" => "created"}
      body = %{"data" => %{"name" => "u1", "scope" => scope, "token" => "nrn_x"}}
      c = client(fn _ -> {201, body} end)

      assert {:ok, %{"name" => "u1", "token" => "nrn_x", "scope" => ^scope}} =
               Client.create_creator_key(c, "u1")

      assert_received {:request, "POST", "/api/v2/creator_keys", body}
      assert body == %{"name" => "u1"}

      c = client(fn _ -> {422, %{"error" => %{"name" => ["has already been taken"]}}} end)
      assert {:error, {422, _}} = Client.create_creator_key(c, "u1")
      c = client(fn _ -> {403, %{"error" => "forbidden", "reason" => "no"}} end)
      assert {:error, {403, %{"error" => "forbidden"}}} = Client.create_creator_key(c, "u1")
    end

    test "list_creator_keys unwraps data" do
      c = client(fn _ -> {200, %{"data" => [%{"name" => "u1"}]}} end)
      assert {:ok, [%{"name" => "u1"}]} = Client.list_creator_keys(c)
      assert_received {:request, "GET", "/api/v2/creator_keys", nil}

      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.list_creator_keys(c)
    end

    test "delete_creator_key encodes the name and returns :ok" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_creator_key(c, "u 1/a")
      assert_received {:request, "DELETE", "/api/v2/creator_keys/u%201%2Fa", nil}
      assert_raise ArgumentError, fn -> Client.delete_creator_key(c, "") end

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.delete_creator_key(c, "nope")
      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.delete_creator_key(c, "u1")
    end

    test "rotate_creator_key posts to the named route and returns the new token" do
      c = client(fn _ -> {200, %{"data" => %{"name" => "u1", "token" => "nrn_new"}}} end)
      assert {:ok, %{"token" => "nrn_new"}} = Client.rotate_creator_key(c, "u 1")
      assert_received {:request, "POST", "/api/v2/creator_keys/u%201/rotate", body}
      assert body == %{}
      assert_raise ArgumentError, fn -> Client.rotate_creator_key(c, "..") end

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.rotate_creator_key(c, "nope")
      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.rotate_creator_key(c, "u1")
    end

    test "get_creator_key gets the named key with its spend" do
      key = %{
        "name" => "u1",
        "spend_caps" => %{"hourly_usd" => "1.00", "daily_usd" => nil},
        "spend" => %{"hourly" => %{"spent_usd" => "0.25", "resets_at" => "2026-01-01T01:00:00Z"}}
      }

      c = client(fn _ -> {200, %{"data" => key}} end)
      assert {:ok, ^key} = Client.get_creator_key(c, "u 1")
      assert_received {:request, "GET", "/api/v2/creator_keys/u%201", nil}
      assert_raise ArgumentError, fn -> Client.get_creator_key(c, "..") end

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.get_creator_key(c, "nope")
    end

    test "update_creator_key sends nil caps as null and leaves out unset ones" do
      c = client(fn _ -> {200, %{"data" => %{"name" => "u1"}}} end)

      assert {:ok, %{"name" => "u1"}} =
               Client.update_creator_key(c, "u 1", hourly_usd: nil, daily_usd: 5)

      assert_received {:request, "PATCH", "/api/v2/creator_keys/u%201", body}
      assert body == %{"spend_caps" => %{"hourly_usd" => nil, "daily_usd" => "5"}}

      assert {:ok, _} = Client.update_creator_key(c, "u1", daily_usd: "2.50")
      assert_received {:request, "PATCH", "/api/v2/creator_keys/u1", body}
      assert body == %{"spend_caps" => %{"daily_usd" => "2.50"}}
      refute Map.has_key?(body["spend_caps"], "hourly_usd")
      assert_raise ArgumentError, fn -> Client.update_creator_key(c, "", daily_usd: 1) end

      c = client(fn _ -> {422, %{"error" => "over cap"}} end)
      assert {:error, {422, _}} = Client.update_creator_key(c, "u1", daily_usd: 999)
      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.update_creator_key(c, "nope", daily_usd: 1)
    end

    test "list_workers unwraps data and passes a 403 through" do
      c = client(fn _ -> {200, %{"data" => [%{"worker_id" => "w1"}]}} end)
      assert {:ok, [%{"worker_id" => "w1"}]} = Client.list_workers(c)
      assert_received {:request, "GET", "/api/v2/workers", nil}

      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.list_workers(c)
    end
  end

  describe "serverless workers" do
    test "create_serverless_worker sends only the options given and returns the secret" do
      sw = %{"id" => 4, "worker_id" => "w1", "secret" => "shh"}
      c = client(fn _ -> {201, %{"data" => sw}} end)

      assert {:ok, %{"secret" => "shh"}} =
               Client.create_serverless_worker(c, "w1", "https://x.test/wake")

      assert_received {:request, "POST", "/api/v2/serverless_workers", body}
      assert body == %{"worker_id" => "w1", "wake_url" => "https://x.test/wake"}

      tools = [%{"name" => "t", "description" => "d", "input_schema" => %{}}]

      assert {:ok, _} =
               Client.create_serverless_worker(c, "w1", "https://x.test/wake",
                 tools: tools,
                 capabilities: ["llm", "tools"],
                 enabled: false,
                 agents: "all"
               )

      assert_received {:request, "POST", "/api/v2/serverless_workers", body}

      assert body == %{
               "worker_id" => "w1",
               "wake_url" => "https://x.test/wake",
               "tools" => tools,
               "capabilities" => ["llm", "tools"],
               "enabled" => false,
               "agents" => "all"
             }

      refute Map.has_key?(body, "secret")
    end

    test "create_serverless_worker returns a 422 and a 403" do
      c = client(fn _ -> {422, %{"error" => %{"worker_id" => ["has already been taken"]}}} end)
      assert {:error, {422, _}} = Client.create_serverless_worker(c, "w1", "https://x.test/w")

      c = client(fn _ -> {403, %{"error" => "forbidden"}} end)
      assert {:error, {403, _}} = Client.create_serverless_worker(c, "w1", "https://x.test/w")
    end

    test "list_serverless_workers unwraps data" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 4, "awake" => false}]}} end)
      assert {:ok, [%{"id" => 4, "awake" => false}]} = Client.list_serverless_workers(c)
      assert_received {:request, "GET", "/api/v2/serverless_workers", nil}
    end

    test "get_serverless_worker unwraps data and passes a 404 through" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 4}}} end)
      assert {:ok, %{"id" => 4}} = Client.get_serverless_worker(c, 4)
      assert_received {:request, "GET", "/api/v2/serverless_workers/4", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.get_serverless_worker(c, 99)
    end

    test "update_serverless_worker sends only the options given" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 4, "enabled" => false}}} end)

      assert {:ok, %{"enabled" => false}} = Client.update_serverless_worker(c, 4, enabled: false)
      assert_received {:request, "PATCH", "/api/v2/serverless_workers/4", body}
      assert body == %{"enabled" => false}

      assert {:ok, _} =
               Client.update_serverless_worker(c, "4",
                 worker_id: "w2",
                 wake_url: "https://y.test/wake",
                 tools: [],
                 capabilities: ["llm"],
                 agents: ["pls"]
               )

      assert_received {:request, "PATCH", "/api/v2/serverless_workers/4", body}

      assert body == %{
               "worker_id" => "w2",
               "wake_url" => "https://y.test/wake",
               "tools" => [],
               "capabilities" => ["llm"],
               "agents" => ["pls"]
             }

      assert {:ok, _} = Client.update_serverless_worker(c, 4, wake_url: nil)
      assert_received {:request, "PATCH", "/api/v2/serverless_workers/4", %{}}
    end

    test "update_serverless_worker returns a 422" do
      c = client(fn _ -> {422, %{"error" => %{"capabilities" => ["should have at least 1"]}}} end)
      assert {:error, {422, _}} = Client.update_serverless_worker(c, 4, capabilities: [])
    end

    test "delete_serverless_worker returns :ok" do
      c = client(fn _ -> {204, nil} end)
      assert :ok = Client.delete_serverless_worker(c, 4)
      assert_received {:request, "DELETE", "/api/v2/serverless_workers/4", nil}
    end

    test "wake_serverless_worker unwraps data" do
      c = client(fn _ -> {202, %{"data" => %{"worker_id" => "w1", "status" => "waking"}}} end)

      assert {:ok, %{"worker_id" => "w1", "status" => "waking"}} =
               Client.wake_serverless_worker(c, 4)

      assert_received {:request, "POST", "/api/v2/serverless_workers/4/wake", body}
      assert body == %{}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.wake_serverless_worker(c, 99)
    end
  end

  describe "run groups" do
    test "list_run_groups sends status only when given" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 1}]}} end)
      assert {:ok, [%{"id" => 1}]} = Client.list_run_groups(c, "my agent")
      assert_received {:request, "GET", "/api/v2/agents/my%20agent/groups", nil}

      assert {:ok, _} = Client.list_run_groups(c, 3, status: "open")
      assert_received {:request, "GET", "/api/v2/agents/3/groups?status=open", nil}
    end

    test "create_run_group sends only what is given" do
      c = client(fn _ -> {201, %{"data" => %{"id" => 5, "runs" => %{}}}} end)
      assert {:ok, %{"id" => 5}} = Client.create_run_group(c, "bot")
      assert_received {:request, "POST", "/api/v2/agents/bot/groups", body}
      assert body == %{}

      assert {:ok, _} =
               Client.create_run_group(c, "bot", name: "batch", budget_usd: 5, metadata: %{"a" => 1})

      assert_received {:request, "POST", "/api/v2/agents/bot/groups", body}
      assert body == %{"name" => "batch", "budget_usd" => 5, "metadata" => %{"a" => 1}}
    end

    test "create_run_group returns a 422" do
      c = client(fn _ -> {422, %{"error" => "budget_usd must be above 0"}} end)
      assert {:error, {422, _}} = Client.create_run_group(c, "bot", budget_usd: 0)
    end

    test "get_run_group returns the group and a 404" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5, "spent_usd" => "0.10"}}} end)
      assert {:ok, %{"spent_usd" => "0.10"}} = Client.get_run_group(c, "bot", 5)
      assert_received {:request, "GET", "/api/v2/agents/bot/groups/5", nil}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.get_run_group(c, "bot", "abc")
    end

    test "update_run_group sends only the options given" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5}}} end)
      assert {:ok, %{"id" => 5}} = Client.update_run_group(c, "bot", 5, name: "renamed")
      assert_received {:request, "PATCH", "/api/v2/agents/bot/groups/5", body}
      assert body == %{"name" => "renamed"}
    end

    test "update_run_group sends nil values" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5}}} end)
      assert {:ok, _} = Client.update_run_group(c, "bot", 5, name: nil, budget_usd: nil)
      assert_received {:request, "PATCH", "/api/v2/agents/bot/groups/5", body}
      assert body == %{"name" => nil, "budget_usd" => nil}
    end

    test "list_run_group_runs sends status and limit only when given" do
      c = client(fn _ -> {200, %{"data" => [%{"id" => 9}]}} end)
      assert {:ok, [%{"id" => 9}]} = Client.list_run_group_runs(c, "bot", 5)
      assert_received {:request, "GET", "/api/v2/agents/bot/groups/5/runs", nil}

      assert {:ok, _} = Client.list_run_group_runs(c, "bot", 5, status: "completed", limit: 50)
      assert_received {:request, "GET", "/api/v2/agents/bot/groups/5/runs?status=completed&limit=50", nil}
    end

    test "close_run_group posts to close" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5, "status" => "closed"}}} end)
      assert {:ok, %{"status" => "closed"}} = Client.close_run_group(c, "bot", 5)
      assert_received {:request, "POST", "/api/v2/agents/bot/groups/5/close", _}
    end

    test "cancel_run_group posts to cancel" do
      c = client(fn _ -> {200, %{"data" => %{"id" => 5, "status" => "cancelled"}}} end)
      assert {:ok, %{"status" => "cancelled"}} = Client.cancel_run_group(c, "bot", 5)
      assert_received {:request, "POST", "/api/v2/agents/bot/groups/5/cancel", _}

      c = client(fn _ -> {404, %{"error" => "not found"}} end)
      assert {:error, {404, _}} = Client.cancel_run_group(c, "nope", 5)
    end
  end
end
