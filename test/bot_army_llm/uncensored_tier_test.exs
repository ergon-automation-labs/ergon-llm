defmodule BotArmyLlm.UncensoredTierTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.NATS.Consumer
  alias BotArmyLlm.UncensoredTier

  @tiers Jason.encode!(%{
           "light" => %{"model" => "m-light", "node" => ""},
           "heavy" => %{"model" => "m-heavy", "node" => "mini"}
         })

  setup do
    System.put_env("OLLAMA_UNCENSORED_TIERS", @tiers)
    on_exit(fn -> System.delete_env("OLLAMA_UNCENSORED_TIERS") end)
    :ok
  end

  describe "apply/2" do
    test "a tier fills in the pillar's model and node" do
      assert {:ok, opts} = UncensoredTier.apply([uncensored_tier: :heavy], :uncensored)
      assert opts[:model] == "m-heavy"
      assert opts[:ollama_node] == "mini"
    end

    test "medium is a tier of its own, parsed and resolved like the others" do
      System.put_env(
        "OLLAMA_UNCENSORED_TIERS",
        Jason.encode!(%{"medium" => %{"model" => "m-medium", "node" => "mini"}})
      )

      assert {:ok, :medium} = UncensoredTier.parse(" Medium ")
      assert "medium" in UncensoredTier.tiers()
      assert {:ok, opts} = UncensoredTier.apply([uncensored_tier: :medium], :uncensored)
      assert opts[:model] == "m-medium"
      assert opts[:ollama_node] == "mini"
    end

    test "a pillar still writing mid is not read as medium" do
      System.put_env(
        "OLLAMA_UNCENSORED_TIERS",
        Jason.encode!(%{"mid" => %{"model" => "m-mid", "node" => ""}})
      )

      assert :error = UncensoredTier.parse("mid")

      assert {:error, {:model_not_configured, {:uncensored, :medium}}} =
               UncensoredTier.apply([uncensored_tier: :medium], :uncensored)
    end

    test "a blank node leaves the node to the router" do
      assert {:ok, opts} = UncensoredTier.apply([uncensored_tier: :light], :uncensored)
      assert opts[:model] == "m-light"
      refute Keyword.has_key?(opts, :ollama_node)
    end

    test "a model the caller already named wins, and so does a named node" do
      assert {:ok, opts} =
               UncensoredTier.apply(
                 [uncensored_tier: :heavy, model: "mine", ollama_node: "air"],
                 :uncensored
               )

      assert opts[:model] == "mine"
      assert opts[:ollama_node] == "air"
    end

    test "no tier leaves the request exactly as it was" do
      assert {:ok, [temperature: 0.5]} = UncensoredTier.apply([temperature: 0.5], :uncensored)
    end

    test "other complexities are never touched, even with a tier" do
      assert {:ok, [uncensored_tier: :heavy]} =
               UncensoredTier.apply([uncensored_tier: :heavy], :medium)
    end

    test "a tier that is not configured is refused by name, never answered by another model" do
      System.put_env("OLLAMA_UNCENSORED_TIERS", Jason.encode!(%{"light" => %{"model" => "m"}}))

      assert {:error, {:model_not_configured, {:uncensored, :heavy}}} =
               UncensoredTier.apply([uncensored_tier: :heavy], :uncensored)

      System.delete_env("OLLAMA_UNCENSORED_TIERS")

      assert {:error, {:model_not_configured, {:uncensored, :light}}} =
               UncensoredTier.apply([uncensored_tier: :light], :uncensored)
    end

    test "a tier that names several nodes offers them as a chain, and pins none" do
      System.put_env(
        "OLLAMA_UNCENSORED_TIERS",
        Jason.encode!(%{"light" => %{"model" => "m", "nodes" => ["mini", "air"]}})
      )

      assert {:ok, opts} = UncensoredTier.apply([uncensored_tier: :light], :uncensored)
      assert opts[:model] == "m"
      assert opts[:ollama_nodes] == ["mini", "air"]
      refute Keyword.has_key?(opts, :ollama_node)
    end

    test "a caller's own node beats the tier's list, and the list is dropped" do
      System.put_env(
        "OLLAMA_UNCENSORED_TIERS",
        Jason.encode!(%{"light" => %{"model" => "m", "nodes" => ["mini", "air"]}})
      )

      assert {:ok, opts} =
               UncensoredTier.apply(
                 [uncensored_tier: :light, ollama_node: "air"],
                 :uncensored
               )

      assert opts[:ollama_node] == "air"
      refute Keyword.has_key?(opts, :ollama_nodes)
    end

    test "the list is cleaned and deduplicated, so a pillar typo is not a node name" do
      System.put_env(
        "OLLAMA_UNCENSORED_TIERS",
        Jason.encode!(%{
          "light" => %{"model" => "m", "nodes" => ["mini", " ", 7, "mini", " air "]}
        })
      )

      assert {:ok, opts} = UncensoredTier.apply([uncensored_tier: :light], :uncensored)
      assert opts[:ollama_nodes] == ["mini", "air"]
    end

    test "an empty list is no list: the tier keeps its single node" do
      System.put_env(
        "OLLAMA_UNCENSORED_TIERS",
        Jason.encode!(%{"heavy" => %{"model" => "m", "node" => "mini", "nodes" => []}})
      )

      assert {:ok, opts} = UncensoredTier.apply([uncensored_tier: :heavy], :uncensored)
      assert opts[:ollama_node] == "mini"
      refute Keyword.has_key?(opts, :ollama_nodes)
    end

    test "unreadable config is the same as unset" do
      for bad <- ["nope", "[]", ~s({"heavy":{"model":""}}), ~s({"heavy":"m"})] do
        System.put_env("OLLAMA_UNCENSORED_TIERS", bad)

        assert {:error, {:model_not_configured, {:uncensored, :heavy}}} =
                 UncensoredTier.apply([uncensored_tier: :heavy], :uncensored)
      end
    end
  end

  describe "chat_opts/2" do
    test "the tier is carried with the uncensored type" do
      opts =
        Consumer.chat_opts(
          %{"model_type" => "uncensored", "uncensored_tier" => "heavy"},
          "interactive"
        )

      assert opts[:uncensored_tier] == :heavy
      assert opts[:model_type] == :uncensored
    end

    test "a tier means nothing without the uncensored type, so it is not carried" do
      assert Keyword.get(
               Consumer.chat_opts(%{"uncensored_tier" => "heavy"}, "interactive"),
               :uncensored_tier
             ) == nil

      opts =
        Consumer.chat_opts(
          %{"model_type" => "heavy", "uncensored_tier" => "heavy"},
          "interactive"
        )

      assert Keyword.get(opts, :uncensored_tier) == nil
    end

    test "an unknown tier is dropped, not minted into an atom" do
      opts =
        Consumer.chat_opts(
          %{"model_type" => "uncensored", "uncensored_tier" => "huge"},
          "interactive"
        )

      assert Keyword.get(opts, :uncensored_tier) == nil
    end
  end

  test "through the client: an unconfigured tier is refused and trips no breaker" do
    System.delete_env("OLLAMA_UNCENSORED_TIERS")
    before = BotArmyLlm.CircuitBreaker.get_state(:ollama).failures

    assert {:error, {:model_not_configured, {:uncensored, :heavy}}} =
             BotArmyLlm.LlmClient.complete("hi", model_type: :uncensored, uncensored_tier: :heavy)

    assert BotArmyLlm.CircuitBreaker.get_state(:ollama).failures == before
  end
end
