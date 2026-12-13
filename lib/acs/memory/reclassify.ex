defmodule Acs.Memory.Reclassify do
  @moduledoc """
  Backfill for operational records the eternal-truth auditor wrongly rejected.

  Finds `rejected` memories whose title or scope matches a pattern and moves
  each into a record kind (`ledger` or `cursor`) as `proposed` via
  `Acs.Memory.Store.reclassify/4`. The original content can't be turned into
  verifiable evidence automatically, so each record cites its own pre-backfill
  text as `text` evidence: the record verifier then parks it as `needs_human`
  until the author adds real evidence (task, memory, document, spec) with
  `update_memory`. Nothing is approved without evidence.
  """

  import Ecto.Query

  alias Acs.Memory.Schema
  alias Acs.Repo

  @kinds ~w(ledger cursor)

  def kinds, do: @kinds

  @doc "Rejected memories in `org` whose title or scope_path contains `match` (case-insensitive)."
  def candidates(org, match) when is_binary(match) and match != "" do
    pattern = "%" <> String.downcase(match) <> "%"

    from(m in Schema,
      where:
        m.org == ^org and m.status == "rejected" and
          (like(fragment("lower(?)", m.title), ^pattern) or
             like(fragment("lower(?)", m.scope_path), ^pattern)),
      order_by: [asc: m.created_at]
    )
    |> Repo.all()
  end

  @doc "The record a rejected row becomes, built only from what the row already says."
  def build_record(%Schema{} = row, "ledger") do
    %{"subject" => row.title, "evidence" => [self_evidence(row)], "backfilled" => true}
  end

  def build_record(%Schema{} = row, "cursor") do
    %{
      "subject" => row.title,
      "position" => String.slice(row.summary || row.content || "", 0, 200),
      "as_of" => row.updated_at && to_string(row.updated_at),
      "evidence" => [self_evidence(row)],
      "backfilled" => true
    }
  end

  # Revision-ledger source for this backfill; must be one Acs.Memory.Commit accepts.
  @source "migration"
  def source, do: @source

  @doc "Reclassifies every candidate; returns `{ok_ids, [{id, reason}]}`."
  def run(org, match, kind, actor) when kind in @kinds do
    Acs.Org.with_current(org, fn ->
      org
      |> candidates(match)
      |> Enum.reduce({[], []}, fn row, {ok, failed} ->
        case Acs.Memory.Store.reclassify(row.id, kind, build_record(row, kind),
               org: org,
               actor: actor,
               source: @source,
               reason: "reclassify: operational record wrongly rejected by the auditor"
             ) do
          {:ok, _} -> {[row.id | ok], failed}
          {:error, reason} -> {ok, [{row.id, reason} | failed]}
        end
      end)
      |> then(fn {ok, failed} -> {Enum.reverse(ok), Enum.reverse(failed)} end)
    end)
  end

  defp self_evidence(row) do
    %{
      "type" => "text",
      "ref" => "pre-backfill content of #{row.id}",
      "excerpt" => String.slice(row.content || "", 0, 1_000)
    }
  end
end
