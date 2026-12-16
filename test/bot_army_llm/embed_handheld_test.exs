defmodule BotArmyLlm.EmbedHandheldTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.EmbeddingConfig
  alias BotArmyLlm.LlmClient

  @env_keys [
    "BOT_ARMY_LLM_EMBED_PROVIDER_CHAIN",
    "BOT_ARMY_LLM_HANDHELD_EMBED_URL",
    "BOT_ARMY_LLM_HANDHELD_EMBED_TIMEOUT_MS"
  ]

  setup do
    previous = Map.new(@env_keys, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    Enum.each(@env_keys, &System.delete_env/1)
    :ok
  end

  test "the embed chain accepts the handheld provider by name, in order" do
    System.put_env("BOT_ARMY_LLM_EMBED_PROVIDER_CHAIN", "handheld,ollama,openrouter")

    assert LlmClient.resolved_embed_provider_chain() == [
             :handheld_embed,
             :ollama_embed,
             :openrouter_embed
           ]
  end

  test "the default embed chain does not include the handheld, so behaviour is unchanged" do
    assert LlmClient.resolved_embed_provider_chain() == [:ollama_embed, :openrouter_embed]
  end

  test "handheld URL is unset when blank and drops a trailing slash when present" do
    assert EmbeddingConfig.handheld_embed_url() == nil

    System.put_env("BOT_ARMY_LLM_HANDHELD_EMBED_URL", "http://100.73.149.104:8091/")
    assert EmbeddingConfig.handheld_embed_url() == "http://100.73.149.104:8091"
  end

  test "handheld timeout defaults to 60s and reads the override" do
    assert EmbeddingConfig.handheld_embed_timeout_ms() == 60_000

    System.put_env("BOT_ARMY_LLM_HANDHELD_EMBED_TIMEOUT_MS", "5000")
    assert EmbeddingConfig.handheld_embed_timeout_ms() == 5_000
  end

  test "a handheld-only chain with no URL configured fails cleanly instead of crashing" do
    System.put_env("BOT_ARMY_LLM_EMBED_PROVIDER_CHAIN", "handheld")

    assert {:error, _reason} = LlmClient.embed("handheld url is unset", "nomic-embed-text")
  end
end
