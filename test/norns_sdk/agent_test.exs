defmodule NornsSdk.AgentTest do
  use ExUnit.Case, async: true

  alias NornsSdk.Agent

  test "new/1 creates agent with defaults" do
    agent = Agent.new(name: "test-bot")
    assert agent.name == "test-bot"
    assert agent.model == "claude-sonnet-5"
    assert agent.mode == :task
    assert agent.on_failure == :retry_last_step
    assert agent.max_steps == 50
    assert agent.tools == []
  end

  test "new/1 accepts all fields" do
    agent =
      Agent.new(
        name: "bot",
        model: "claude-haiku-4-5-20251001",
        system_prompt: "You are helpful.",
        mode: :conversation,
        checkpoint_policy: :every_step,
        context_window: 10,
        max_steps: 25,
        on_failure: :stop
      )

    assert agent.mode == :conversation
    assert agent.checkpoint_policy == :every_step
    assert agent.context_window == 10
    assert agent.max_steps == 25
    assert agent.on_failure == :stop
  end

  test "to_registration/1 produces wire format" do
    agent = Agent.new(name: "bot", mode: :conversation)
    reg = Agent.to_registration(agent)

    assert reg["name"] == "bot"
    assert reg["mode"] == "conversation"
    assert reg["on_failure"] == "retry_last_step"
    assert is_list(reg["tools"])
  end

  test "registers context_policy with a default keep" do
    agent = Agent.new(name: "a", context_policy: %{compact_at: 100_000}, context_strategy: :none)

    assert Agent.to_registration(agent)["context_policy"] == %{
             "compact_at" => 100_000,
             "keep" => 20
           }

    assert Agent.to_registration(Agent.new(name: "b"))["context_policy"] == nil
  end

  test "to_body/1 sends builtins, packs, owners, caller rules, input policy, role and family" do
    agent =
      Agent.new(
        name: "pls",
        purpose: "Personal assistant.",
        builtins: ["ask_human", "history_search"],
        packs: ["coding"],
        owners: ["person:slack-acme:U123"],
        caller_rules: [%{tools: ["gmail_*"], callers: ["owner", "trigger"], shared: false}],
        input_policy: :steer,
        debounce_ms: 800,
        role: :entry_point,
        family: "pls"
      )

    body = Agent.to_body(agent)
    assert body["role"] == "entry_point"
    assert body["family"] == "pls"
    assert body["purpose"] == "Personal assistant."
    assert body["model_config"]["input_policy"] == "steer"
    assert body["model_config"]["debounce_ms"] == 800

    assert body["model_config"]["tools"] == %{
             "mode" => "allowlist",
             "allowed_tools" => [],
             "packs" => ["coding"],
             "builtins" => ["ask_human", "history_search"],
             "owners" => ["person:slack-acme:U123"],
             "caller_rules" => [
               %{"tools" => ["gmail_*"], "callers" => ["owner", "trigger"], "shared" => false}
             ]
           }
  end

  test "to_body/1 leaves unset policies out" do
    body = Agent.to_body(Agent.new(name: "bot"))
    refute Map.has_key?(body["model_config"], "tools")
    refute Map.has_key?(body["model_config"], "input_policy")
    refute Map.has_key?(body, "role")

    assert Agent.to_body(Agent.new(name: "bot", builtins: []))["model_config"]["tools"] == %{
             "builtins" => []
           }
  end

  test "new/1 rejects unknown builtins, roles and input policies" do
    assert_raise ArgumentError, ~r/list_runs/, fn ->
      Agent.new(name: "a", builtins: ["list_runs"])
    end

    assert_raise ArgumentError, ~r/role/, fn -> Agent.new(name: "a", role: :boss) end

    assert_raise ArgumentError, ~r/input_policy/, fn ->
      Agent.new(name: "a", input_policy: :shout)
    end
  end

  test "acting_for/1 follows an agent caller to its parent's caller" do
    person = %{"kind" => "person", "id" => "slack-acme:U1"}
    assert NornsSdk.acting_for(%{"kind" => "agent", "for" => person}) == person
    assert NornsSdk.acting_for(person) == person
  end
end
