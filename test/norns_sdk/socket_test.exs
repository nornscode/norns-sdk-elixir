defmodule NornsSdk.SocketTest do
  @moduledoc "The worker and the stream client against a simulated Norns socket."
  use Slipstream.SocketTest

  alias NornsSdk.{Agent, StreamClient, StreamEvent, Worker}

  defmodule Echo do
    use NornsSdk.Tool, name: "echo", description: "Echo the text."

    def input_schema, do: %{"type" => "object"}
    def execute(%{"text" => text}), do: {:ok, text}
  end

  # Answers the REST calls that register the agent: none yet, then created.
  defmodule Rest do
    def run(request) do
      data = if request.method == :get, do: [], else: %{"id" => 1, "name" => "bot"}
      {request, Req.Response.json(%{"data" => data})}
    end
  end

  defp start_worker do
    start_supervised!(
      {Worker,
       url: "http://norns.test",
       api_key: "nrn_test",
       agent: Agent.new(name: "bot", tools: [Echo]),
       worker_id: "w1",
       req_options: [adapter: Rest, retry: false],
       connect_options: [test_mode?: true]}
    )
  end

  test "the worker connects, joins and answers a tool task" do
    worker = start_worker()

    connect_and_assert_join(worker, "worker:lobby", %{"worker_id" => "w1"}, :ok)

    push(worker, "worker:lobby", "tool_task", %{
      "task_id" => "t1",
      "tool_name" => "echo",
      "input" => %{"text" => "hi"}
    })

    assert_push("worker:lobby", "tool_result", %{
      "task_id" => "t1",
      "status" => "ok",
      "result" => "hi"
    })
  end

  test "the worker joins again after a disconnect" do
    worker = start_worker()
    connect_and_assert_join(worker, "worker:lobby", %{}, :ok)

    disconnect(worker, :closed)

    connect_and_assert_join(worker, "worker:lobby", %{"worker_id" => "w1"}, :ok)
  end

  test "the stream client forwards events until the run ends" do
    {:ok, stream} =
      StreamClient.start_link(
        base_url: "http://norns.test",
        agent_id: 4,
        run_id: 9,
        connect_options: [test_mode?: true]
      )

    connect_and_assert_join(stream, "agent:4", %{"run_id" => 9}, :ok)
    ref = Process.monitor(stream)
    push(stream, "agent:4", "completed", %{"output" => "done"})

    assert_receive {:norns_event, ^stream,
                    %StreamEvent{type: "completed", data: %{"output" => "done"}}}

    assert_receive {:DOWN, ^ref, :process, ^stream, :normal}
  end
end
