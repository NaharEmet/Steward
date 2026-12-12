defmodule Acs.MCP.Tools.RecordHandlersTest do
  use Acs.DataCase, async: false

  alias Acs.MCP.Tools.MemoryHandlers
  alias Acs.MCP.Tools.RecordHandlers
  alias Acs.Memory.Indexer
  alias Acs.Memory.RecordVerifier
  alias Acs.Memory.Store

  @auth %{
    "_auth_agent_id" => "alice@acme.com",
    "_auth_role" => "collaborator",
    "_auth_authority_level" => "standard",
    "_auth_authority_sort_order" => 3
  }
  @evidence [%{"type" => "text", "ref" => "weekly metrics"}]

  defp uniq, do: System.unique_integer([:positive])
  defp row(id), do: Indexer.get_memory(id, Acs.Org.current())
  defp record(id), do: Jason.decode!(row(id).record_json)

  defp save(kind, record, extra \\ %{}) do
    {:ok, %{id: id}} =
      MemoryHandlers.save_memory(
        Map.merge(
          %{
            "kind" => kind,
            "title" => "#{kind} #{uniq()}",
            "content" => "Record body",
            "scope_path" => "product/bets",
            "visibility" => "org",
            "record" => Map.put(record, "evidence", @evidence)
          },
          Map.merge(@auth, extra)
        )
      )

    id
  end

  defp bet(due_at), do: save("bet", %{"claim" => "c", "due_at" => due_at, "settle_by" => "s"})

  defp stub(verdict, conflicts \\ []) do
    fn _id, _payload, _evidence ->
      {:ok, %{"verdict" => verdict, "reasoning" => "stub", "conflicts" => conflicts}}
    end
  end

  describe "settle_bet" do
    test "records the settlement once" do
      id = bet("2026-12-10")

      assert {:ok, %{settlement: %{"outcome" => "won"}}} =
               RecordHandlers.settle_bet(
                 Map.merge(@auth, %{
                   "memory_id" => id,
                   "outcome" => "won",
                   "evidence" => [%{"type" => "url", "ref" => "https://example.com/report"}]
                 })
               )

      assert record(id)["settlement"]["settled_by"] == "alice@acme.com"

      assert {:error, "Bet is already settled"} =
               RecordHandlers.settle_bet(
                 Map.merge(@auth, %{
                   "memory_id" => id,
                   "outcome" => "lost",
                   "evidence" => @evidence
                 })
               )
    end

    test "validates outcome, evidence and kind" do
      id = bet("2026-12-10")
      base = Map.merge(@auth, %{"memory_id" => id})

      assert {:error, msg} =
               RecordHandlers.settle_bet(
                 Map.merge(base, %{"outcome" => "maybe", "evidence" => @evidence})
               )

      assert msg =~ "outcome"

      assert {:error, msg} =
               RecordHandlers.settle_bet(Map.merge(base, %{"outcome" => "won", "evidence" => []}))

      assert msg =~ "evidence"

      ledger = save("ledger", %{"subject" => "x"})

      assert {:error, msg} =
               RecordHandlers.settle_bet(
                 Map.merge(@auth, %{
                   "memory_id" => ledger,
                   "outcome" => "won",
                   "evidence" => @evidence
                 })
               )

      assert msg =~ "not a bet"
    end

    test "an approved bet's settlement is re-verified without a status change" do
      id = bet("2026-12-10")
      {:ok, _} = Store.transition(id, "approved")
      refute RecordVerifier.pending?(row(id), DateTime.add(DateTime.utc_now(), 3600))

      {:ok, _} =
        RecordHandlers.settle_bet(
          Map.merge(@auth, %{"memory_id" => id, "outcome" => "void", "evidence" => @evidence})
        )

      assert RecordVerifier.pending?(row(id), DateTime.add(DateTime.utc_now(), 3600))
    end
  end

  describe "query_memories due-bet filters" do
    test "lists unsettled bets due before a date, oldest due first" do
      late = bet("2026-12-11")
      due = bet("2026-12-09")
      earliest = bet("2026-12-01")
      settled = bet("2026-12-05")
      future = bet("2027-01-30")

      {:ok, _} =
        RecordHandlers.settle_bet(
          Map.merge(@auth, %{"memory_id" => settled, "outcome" => "won", "evidence" => @evidence})
        )

      {:ok, %{memories: memories}} =
        MemoryHandlers.query_memories(
          Map.merge(@auth, %{"due_before" => "2026-12-10", "settled" => false})
        )

      ids = Enum.map(memories, & &1.id)
      assert Enum.take(Enum.filter(ids, &(&1 in [due, earliest])), 2) == [earliest, due]
      refute late in ids
      refute settled in ids
      refute future in ids
      assert hd(memories).record["due_at"]
    end

    test "rejects an unparseable due_before" do
      assert {:error, _} =
               MemoryHandlers.query_memories(Map.merge(@auth, %{"due_before" => "soon"}))
    end
  end

  describe "resolve_record_contest" do
    defp closed_task do
      slug = "contest-evidence-#{uniq()}"

      %Acs.Acs.Task{}
      |> Acs.Acs.Task.changeset(%{
        "slug" => slug,
        "title" => "Pricing page",
        "description" => "Pricing change declined",
        "status" => "done",
        "created_by_agent" => "dev_test",
        "org" => Acs.Org.current()
      })
      |> Repo.insert!()

      slug
    end

    defp contested do
      {:ok, %{id: id}} =
        MemoryHandlers.save_memory(
          Map.merge(@auth, %{
            "kind" => "ledger",
            "title" => "Product ledger #{uniq()}",
            "content" => "Pricing change accepted",
            "scope_path" => "product/ledger",
            "visibility" => "org",
            "record" => %{
              "subject" => "pricing",
              "decision" => "accepted",
              "evidence" => [%{"type" => "task", "ref" => closed_task()}]
            }
          })
        )

      :contested =
        RecordVerifier.verify_row(row(id), stub("contradicted", ["task says declined"]))

      id
    end

    defp resolve(id, resolution, extra \\ %{}) do
      RecordHandlers.resolve_record_contest(
        Map.merge(
          @auth,
          Map.merge(
            %{"memory_id" => id, "resolution" => resolution, "decided_by" => "Nahar"},
            extra
          )
        )
      )
    end

    test "requires an open contest and a human decision-maker" do
      id = save("ledger", %{"subject" => "pricing"})
      assert {:error, "Record has no open contest"} = resolve(id, "uphold")

      id = contested()
      assert {:error, msg} = resolve(id, "uphold", %{"decided_by" => " "})
      assert msg =~ "decided_by"
    end

    test "uphold approves and closes the contest and its user task" do
      id = contested()
      slug = record(id)["contest"]["user_task"]

      assert {:ok, %{status: "approved", resolution: "uphold"}} = resolve(id, "uphold")
      contest = record(id)["contest"]
      assert contest["resolution"] == "uphold"
      assert contest["decided_by"] == "Nahar"
      refute RecordVerifier.open_contest?(record(id))
      assert Acs.Acs.get_task(slug).status == "done"
    end

    test "withdraw rejects the record" do
      id = contested()
      assert {:ok, %{status: "rejected"}} = resolve(id, "withdraw")
    end

    test "amend patches the record and sends it back for verification" do
      id = contested()

      assert {:ok, %{status: "proposed", resolution: "amend"}} =
               resolve(id, "amend", %{"record" => %{"decision" => "declined"}})

      assert record(id)["decision"] == "declined"
      assert RecordVerifier.pending?(row(id), DateTime.add(DateTime.utc_now(), 3600))
    end
  end

  describe "Store.reclassify" do
    test "moves a wrongly rejected memory into a record kind, back to proposed" do
      {:ok, %{id: id}} =
        MemoryHandlers.save_memory(
          Map.merge(@auth, %{
            "kind" => "observation",
            "title" => "Product ledger baseline #{uniq()}",
            "content" => "Baseline for the week",
            "scope_path" => "product/ledger",
            "visibility" => "org"
          })
        )

      {:ok, _} = Store.transition(id, "rejected", reason: "auditor: not an eternal truth")

      assert {:ok, _} =
               Store.reclassify(id, "ledger", %{"subject" => "baseline", "evidence" => @evidence})

      r = row(id)
      assert r.kind == "ledger"
      assert r.status == "proposed"
      assert is_nil(r.auditor_flags)
      assert RecordVerifier.pending?(r, DateTime.add(DateTime.utc_now(), 3600))
    end

    test "refuses non-record kinds and approved rows" do
      id = save("ledger", %{"subject" => "x"})
      assert {:error, {:not_a_record_kind, "learning"}} = Store.reclassify(id, "learning", %{})
      {:ok, _} = Store.transition(id, "approved")

      assert {:error, {:cannot_reclassify_from, "approved"}} =
               Store.reclassify(id, "ledger", %{"subject" => "x", "evidence" => @evidence})
    end
  end
end
