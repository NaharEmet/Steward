defmodule Acs.Memory.ReclassifyTest do
  use Acs.DataCase, async: false

  alias Acs.MCP.Tools.MemoryHandlers
  alias Acs.Memory.Indexer
  alias Acs.Memory.Reclassify
  alias Acs.Memory.RecordVerifier
  alias Acs.Memory.Store

  defp rejected(title) do
    {:ok, %{id: id}} =
      MemoryHandlers.save_memory(%{
        "kind" => "observation",
        "title" => title,
        "content" => "Weekly baseline: 3 proposals open",
        "scope_path" => "product/ledger",
        "visibility" => "org",
        "_auth_agent_id" => "alice@acme.com",
        "_auth_role" => "collaborator",
        "_auth_authority_level" => "standard",
        "_auth_authority_sort_order" => 3
      })

    {:ok, _} = Store.transition(id, "rejected", reason: "not an eternal truth")
    id
  end

  test "dry-run candidates match title case-insensitively and only rejected rows" do
    n = System.unique_integer([:positive])
    a = rejected("Product Ledger baseline #{n}")
    _other = rejected("Unrelated #{n}")
    org = Acs.Org.current()

    ids = org |> Reclassify.candidates("product ledger baseline #{n}") |> Enum.map(& &1.id)
    assert ids == [a]
  end

  test "run reclassifies to proposed records that the verifier parks for a human" do
    n = System.unique_integer([:positive])
    a = rejected("Product ledger week #{n}")
    org = Acs.Org.current()

    assert {[^a], []} =
             Reclassify.run(org, "product ledger week #{n}", "ledger", %{type: "system", id: "t"})

    row = Indexer.get_memory(a, org)
    assert {row.kind, row.status} == {"ledger", "proposed"}
    assert Jason.decode!(row.record_json)["backfilled"] == true

    stub = fn _, _, _ ->
      {:ok, %{"verdict" => "consistent", "reasoning" => "", "conflicts" => []}}
    end

    assert :needs_human = RecordVerifier.verify_row(row, stub)
    assert Reclassify.candidates(org, "product ledger week #{n}") == []
  end
end
