defmodule Acs.Memory.RecordKindsTest do
  use Acs.DataCase, async: false

  alias Acs.MCP.Tools.MemoryHandlers
  alias Acs.Memory.Indexer

  @evidence [%{"type" => "task", "ref" => "some-closed-task"}]

  defp base(kind, extra) do
    Map.merge(
      %{
        "id" => "#{kind}_x",
        "kind" => kind,
        "status" => "proposed",
        "title" => "t",
        "content" => "c",
        "scope_path" => "product/ledger",
        "importance" => 3
      },
      extra
    )
  end

  defp args(kind, title, record, extra \\ %{}) do
    Map.merge(
      %{
        "kind" => kind,
        "title" => title,
        "content" => "Record body for #{title}",
        "scope_path" => "product/ledger",
        "visibility" => "org",
        "record" => record,
        "_auth_agent_id" => "alice@acme.com",
        "_auth_role" => "collaborator",
        "_auth_authority_level" => "standard",
        "_auth_authority_sort_order" => 3
      },
      extra
    )
  end

  defp uniq, do: System.unique_integer([:positive])

  describe "Acs.Memory.validate/1 for record kinds" do
    test "accepts each kind with a well-formed record" do
      assert :ok =
               Acs.Memory.validate(
                 base("ledger", %{"record" => %{"evidence" => @evidence, "subject" => "x"}})
               )

      assert :ok =
               Acs.Memory.validate(
                 base("cursor", %{
                   "record" => %{"evidence" => @evidence, "subject" => "x", "position" => "3/10"}
                 })
               )

      assert :ok =
               Acs.Memory.validate(
                 base("bet", %{
                   "record" => %{
                     "evidence" => @evidence,
                     "due_at" => "2026-12-10",
                     "settle_by" => "traffic share > 20%"
                   }
                 })
               )
    end

    test "rejects records without evidence" do
      assert {:error, errors} =
               Acs.Memory.validate(base("ledger", %{"record" => %{"subject" => "x"}}))

      assert Enum.any?(errors, &String.contains?(&1, "evidence"))

      assert {:error, _} = Acs.Memory.validate(base("ledger", %{}))
    end

    test "bets need due_at and settle_by; due_at must parse" do
      assert {:error, errors} =
               Acs.Memory.validate(base("bet", %{"record" => %{"evidence" => @evidence}}))

      assert Enum.any?(errors, &String.contains?(&1, "due_at"))
      assert Enum.any?(errors, &String.contains?(&1, "settle_by"))

      assert {:error, _} =
               Acs.Memory.validate(
                 base("bet", %{
                   "record" => %{"evidence" => @evidence, "due_at" => "soon", "settle_by" => "y"}
                 })
               )
    end

    test "non-record kinds may not carry a record" do
      assert {:error, _} =
               Acs.Memory.validate(base("learning", %{"record" => %{"evidence" => @evidence}}))
    end

    test "record kinds default to proposed, never auto-approved or audited" do
      assert Acs.Memory.new(%{"kind" => "ledger"}).status == "proposed"
      refute "ledger" in Acs.Memory.auditable_kinds()
      refute "bet" in Acs.Memory.auditable_kinds()
      refute "cursor" in Acs.Memory.auditable_kinds()
    end

    test "to_yaml_map omits record when nil so existing hashes are unchanged" do
      refute Map.has_key?(
               Acs.Memory.to_yaml_map(Acs.Memory.new(%{"kind" => "learning"})),
               "record"
             )
    end
  end

  describe "save_memory with record kinds" do
    test "saves a ledger entry without intake confirmation and round-trips the record" do
      record = %{"evidence" => @evidence, "subject" => "pricing page", "decision" => "proposed"}

      assert {:ok, %{id: id, status: "proposed"}} =
               MemoryHandlers.save_memory(args("ledger", "Product ledger #{uniq()}", record))

      row = Indexer.get_memory(id, Acs.Org.current())
      assert row.kind == "ledger"
      assert Jason.decode!(row.record_json) == record
    end

    test "ledger entries with similar titles are not blocked as near-duplicates" do
      n = uniq()
      record = %{"evidence" => @evidence, "subject" => "s"}

      assert {:ok, %{id: a}} =
               MemoryHandlers.save_memory(args("ledger", "Product ledger week #{n} A", record))

      assert {:ok, %{id: b}} =
               MemoryHandlers.save_memory(args("ledger", "Product ledger week #{n} B", record))

      refute a == b
    end

    test "cursor saves for the same subject move one row in place" do
      subject = "review-queue-#{uniq()}"

      assert {:ok, %{id: id}} =
               MemoryHandlers.save_memory(
                 args("cursor", "Review cursor", %{
                   "evidence" => @evidence,
                   "subject" => subject,
                   "position" => "item 3"
                 })
               )

      assert {:ok, %{id: ^id, updated: true}} =
               MemoryHandlers.save_memory(
                 args("cursor", "Review cursor (later)", %{
                   "evidence" => @evidence,
                   "subject" => subject,
                   "position" => "item 7"
                 })
               )

      row = Indexer.get_memory(id, Acs.Org.current())
      assert Jason.decode!(row.record_json)["position"] == "item 7"
    end

    test "a record kind without evidence fails validation" do
      assert {:error, msg} =
               MemoryHandlers.save_memory(
                 args("bet", "Bet #{uniq()}", %{"due_at" => "2026-12-10"})
               )

      assert msg =~ "evidence"
    end
  end
end
