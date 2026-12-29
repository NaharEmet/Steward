defmodule Acs.Memory.RecordVerifierTest do
  use Acs.DataCase, async: false

  alias Acs.MCP.Tools.MemoryHandlers
  alias Acs.Memory.Indexer
  alias Acs.Memory.RecordVerifier

  @future DateTime.add(DateTime.utc_now(), 3600, :second)

  defp uniq, do: System.unique_integer([:positive])

  defp closed_task do
    slug = "ledger-evidence-#{uniq()}"

    %Acs.Acs.Task{}
    |> Acs.Acs.Task.changeset(%{
      "slug" => slug,
      "title" => "Ship pricing page",
      "description" => "Pricing page change accepted and shipped",
      "status" => "done",
      "created_by_agent" => "dev_test",
      "org" => Acs.Org.current()
    })
    |> Repo.insert!()

    slug
  end

  defp save_ledger(evidence) do
    {:ok, %{id: id}} =
      MemoryHandlers.save_memory(%{
        "kind" => "ledger",
        "title" => "Product ledger #{uniq()}",
        "content" => "Pricing page change accepted",
        "scope_path" => "product/ledger",
        "visibility" => "org",
        "record" => %{
          "evidence" => evidence,
          "subject" => "pricing page",
          "decision" => "accepted"
        },
        "_auth_agent_id" => "alice@acme.com",
        "_auth_role" => "collaborator",
        "_auth_authority_level" => "standard",
        "_auth_authority_sort_order" => 3
      })

    id
  end

  defp row(id), do: Indexer.get_memory(id, Acs.Org.current())
  defp flags(id), do: Jason.decode!(row(id).auditor_flags || "{}")

  defp stub(verdict, conflicts \\ []) do
    test = self()

    fn _id, payload, evidence ->
      send(test, {:checked, payload, evidence})
      {:ok, %{"verdict" => verdict, "reasoning" => "stub #{verdict}", "conflicts" => conflicts}}
    end
  end

  test "consistent record with resolved evidence is approved" do
    id = save_ledger([%{"type" => "task", "ref" => closed_task()}])

    assert :approved = RecordVerifier.verify_row(row(id), stub("consistent"))
    assert_received {:checked, _payload, [%{"status" => "resolved", "text" => text}]}
    assert text =~ "Ship pricing page"
    assert row(id).status == "approved"
    assert flags(id)["record_verdict"] == "consistent"
  end

  test "a missing reference parks the record for a human instead of approving it" do
    id = save_ledger([%{"type" => "task", "ref" => "no-such-task-#{uniq()}"}])

    assert :needs_human = RecordVerifier.verify_row(row(id), stub("consistent"))
    assert row(id).status == "proposed"
    assert flags(id)["needs_human"] == true
    refute RecordVerifier.pending?(row(id), @future)
  end

  test "unverifiable-only evidence needs a human" do
    id = save_ledger([%{"type" => "commit", "ref" => "abc123"}])

    assert :needs_human = RecordVerifier.verify_row(row(id), stub("consistent"))
    assert flags(id)["needs_human_reason"] =~ "no evidence"
  end

  test "a contradiction is contested and sent back, never rejected" do
    id = save_ledger([%{"type" => "task", "ref" => closed_task()}])

    assert :contested =
             RecordVerifier.verify_row(row(id), stub("contradicted", ["task says declined"]))

    r = row(id)
    assert r.status == "proposed"
    contest = Jason.decode!(r.record_json)["contest"]
    assert contest["conflicts"] == ["task says declined"]
    assert is_binary(contest["user_task"])

    task = Acs.Acs.get_task(contest["user_task"])
    assert task.kind == "user"
    assert task.assignee == "alice@acme.com"

    # Open contests wait for resolution instead of being re-checked.
    refute RecordVerifier.pending?(r, @future)
  end

  test "a check that keeps failing stops after 3 tries until it is requeued" do
    id = save_ledger([%{"type" => "task", "ref" => closed_task()}])
    test = self()

    fail = fn _id, _payload, _evidence ->
      send(test, :called)
      {:error, :provider_down}
    end

    later = DateTime.add(DateTime.utc_now(), -1) |> DateTime.to_iso8601()

    for attempt <- 1..3 do
      assert RecordVerifier.pending?(row(id), @future)
      assert {:error, :provider_down} = RecordVerifier.verify_row(row(id), fail)
      assert_received :called
      assert flags(id)["audit_attempts"] == attempt
      refute RecordVerifier.pending?(row(id), @future)

      # Let the backoff run out.
      expired = Map.replace(flags(id), "audit_retry_at", later)
      Acs.Memory.AuditRetry.write(row(id).id, expired)
    end

    refute RecordVerifier.pending?(row(id), @future)
    assert flags(id)["audit_gave_up"]

    assert Acs.Memory.AuditRetry.requeue(Acs.Org.current()) == 1
    assert RecordVerifier.pending?(row(id), @future)
    assert :approved = RecordVerifier.verify_row(row(id), stub("consistent"))
    refute flags(id)["audit_gave_up"]
  end

  test "a check that raises or exits counts as a failed try" do
    id = save_ledger([%{"type" => "task", "ref" => closed_task()}])

    assert {:error, _} = RecordVerifier.verify_row(row(id), fn _, _, _ -> raise "boom" end)
    assert {:error, _} = RecordVerifier.verify_row(row(id), fn _, _, _ -> exit(:timeout) end)
    assert flags(id)["audit_attempts"] == 2
  end

  test "open contests reach the author's guidance packet until resolved" do
    id = save_ledger([%{"type" => "task", "ref" => closed_task()}])
    :contested = RecordVerifier.verify_row(row(id), stub("contradicted", ["declined"]))

    packet =
      Acs.Memory.Guidance.generate("product/ledger", agent_id: "alice@acme.com", mode: :mcp)

    assert [%{id: ^id, conflicts: ["declined"]}] = packet.open_record_contests.records

    other = Acs.Memory.Guidance.generate("product/ledger", agent_id: "bob@acme.com", mode: :mcp)
    refute Map.has_key?(other, :open_record_contests)
  end

  test "a revised record is checked again; an unchanged one is not" do
    id = save_ledger([%{"type" => "commit", "ref" => "abc123"}])
    assert RecordVerifier.pending?(row(id), @future)

    :needs_human = RecordVerifier.verify_row(row(id), stub("insufficient"))
    refute RecordVerifier.pending?(row(id), @future)

    {:ok, _} =
      Acs.Memory.Store.revise(id, %{
        "record" => %{
          "evidence" => [%{"type" => "task", "ref" => closed_task()}],
          "subject" => "pricing page"
        }
      })

    assert RecordVerifier.pending?(row(id), @future)
  end

  test "rows inside the cooling-off window are not picked up yet" do
    id = save_ledger([%{"type" => "commit", "ref" => "abc123"}])
    refute RecordVerifier.pending?(row(id), DateTime.add(DateTime.utc_now(), -3600, :second))
  end
end
