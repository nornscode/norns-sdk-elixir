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
end
