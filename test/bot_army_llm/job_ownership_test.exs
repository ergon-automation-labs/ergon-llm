defmodule BotArmyLlm.JobOwnershipTest do
  use ExUnit.Case, async: true

  # `llm.job.status` has one subscriber per llm_proxy and no queue group, so every proxy
  # receives every poll and the fastest reply wins. A job lives in the ETS table of the
  # node that created it, so a bare-UUID poll lets the node that never saw the job answer
  # `job_not_found` first. Measured 2026-12-16: five polls out of five for a job accepted
  # on air came back not-found from mini's proxy in ~24 ms each.
  #
  # The fix is that an id names its owner and a stranger stays quiet. These tests pin the
  # rule: only the owner answers, and an id minted before the prefix still answers.
  alias BotArmyLlm.JobStore
  alias BotArmyLlm.NATS.Consumer

  @foreign "some-other-node@elsewhere:0b8f5c1e-1111-2222-3333-444455556666"

  defp own_id do
    id = JobStore.new_id()
    on_exit(fn -> JobStore.sweep(0) end)
    id
  end

  describe "new_id/0" do
    test "names this node and carries a UUID" do
      id = JobStore.new_id()

      assert [owner, uuid] = String.split(id, ":")
      assert owner == JobStore.owner()
      assert String.length(uuid) == 36
    end

    test "two ids are different" do
      refute JobStore.new_id() == JobStore.new_id()
    end
  end

  describe "owned_here?/1" do
    test "an id minted here is ours" do
      assert JobStore.owned_here?(JobStore.new_id())
    end

    test "an id naming another node is not" do
      refute JobStore.owned_here?(@foreign)
    end

    test "a bare UUID has no owner to check, so it is not refused" do
      assert JobStore.owned_here?("0b8f5c1e-1111-2222-3333-444455556666")
    end
  end

  describe "job_status_response/1" do
    test "a job this node holds is reported" do
      id = own_id()
      JobStore.create(id, %{subject: "llm.request.chat"})

      reply = Consumer.job_status_response(%{"job_id" => id})

      assert reply["ok"] == true
      assert reply["job_id"] == id
      assert reply["status"] == "pending"
    end

    test "an id of this node that it does not hold is job_not_found" do
      reply = Consumer.job_status_response(%{"job_id" => JobStore.new_id()})

      assert reply["ok"] == false
      assert reply["error"] == "job_not_found"
    end

    test "an id naming another node is ignored, not denied" do
      assert Consumer.job_status_response(%{"job_id" => @foreign}) == :ignore
    end

    test "a bare UUID still answers" do
      reply = Consumer.job_status_response(%{"job_id" => "0b8f5c1e-1111-2222-3333-444455556666"})

      assert reply["error"] == "job_not_found"
    end

    test "no id at all is a refusal about the request, not about ownership" do
      assert Consumer.job_status_response(%{}) == %{"ok" => false, "error" => "missing_job_id"}
    end
  end

  describe "job_cancel_response/2" do
    test "an id naming another node is ignored" do
      assert Consumer.job_cancel_response(%{"job_id" => @foreign}, NotAQueue) == :ignore
    end
  end
end
