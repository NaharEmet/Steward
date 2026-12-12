defmodule Acs.MCP.Tools.RecordHandlers do
  @moduledoc """
  MCP handlers for operational records (`ledger`, `cursor`, `bet` memories):

  - `settle_bet` — writes a bet's settlement once; the record verifier then
    checks the settlement against its evidence.
  - `resolve_record_contest` — records the human decision on a record the
    verifier contested: `amend` (fix the record, re-verified), `uphold`
    (a human confirms the record as written → approved) or `withdraw`
    (the author drops it → rejected, with the decision in history).
  - `due_bets/2` — the filter behind `query_memories(due_before:, settled:)`.
  """

  alias Acs.Abac
  alias Acs.Memory.Indexer
  alias Acs.Memory.Store

  @outcomes ~w(won lost void)
  @resolutions ~w(amend uphold withdraw)

  def settle_bet(args) do
    org = Acs.Org.current()

    with {:ok, row, id} <- fetch(args["memory_id"], org),
         :ok <- require_kind(row, "bet"),
         :ok <- authorize(args, row),
         record = decode(row.record_json),
         :ok <- not_settled(record),
         {:ok, outcome} <- one_of(args["outcome"], @outcomes, "outcome"),
         {:ok, evidence} <- evidence(args["evidence"]) do
      settlement = %{
        "outcome" => outcome,
        "evidence" => evidence,
        "notes" => args["notes"],
        "settled_at" => now(),
        "settled_by" => actor_id(args)
      }

      revise(
        id,
        %{"record" => Map.put(record, "settlement", settlement)},
        args,
        "Settle bet #{id}: #{outcome}"
      )
      |> case do
        {:ok, memory} ->
          {:ok,
           %{
             id: id,
             status: memory.status,
             settlement: settlement,
             message: "Bet settled as #{outcome}; the record verifier will check the evidence."
           }}

        error ->
          error
      end
    end
  end

  def resolve_record_contest(args) do
    org = Acs.Org.current()

    with {:ok, row, id} <- fetch(args["memory_id"], org),
         :ok <- require_record(row),
         :ok <- authorize(args, row),
         record = decode(row.record_json),
         {:ok, contest} <- open_contest(record),
         {:ok, resolution} <- one_of(args["resolution"], @resolutions, "resolution"),
         {:ok, decided_by} <- required(args["decided_by"], "decided_by (the human who decided)") do
      resolved =
        Map.merge(contest, %{
          "resolved_at" => now(),
          "resolution" => resolution,
          "decided_by" => decided_by,
          "notes" => args["notes"]
        })

      result = apply_resolution(resolution, id, row, record, resolved, args)
      close_user_task(contest["user_task"], args)
      result
    end
  end

  defp apply_resolution("amend", id, _row, record, resolved, args) do
    patch = if is_map(args["record"]), do: args["record"], else: %{}
    new_record = record |> Map.merge(patch) |> Map.put("contest", resolved)

    revise_patch =
      %{"record" => new_record}
      |> maybe_put("content", args["content"])

    with {:ok, memory} <- revise(id, revise_patch, args, "Amend contested record #{id}") do
      {:ok,
       %{
         id: id,
         status: memory.status,
         resolution: "amend",
         message: "Record amended; the record verifier will check it again."
       }}
    end
  end

  defp apply_resolution(resolution, id, _row, record, resolved, args)
       when resolution in ~w(uphold withdraw) do
    status = if resolution == "uphold", do: "approved", else: "rejected"

    with {:ok, _} <-
           revise(
             id,
             %{"record" => Map.put(record, "contest", resolved)},
             args,
             "Contest on #{id} resolved: #{resolution}"
           ),
         {:ok, %{memory: memory}} <-
           Store.transition(id, status,
             org: Acs.Org.current(),
             actor: actor(args),
             source: "mcp",
             reason: "contest #{resolution} by #{resolved["decided_by"]}",
             message: "Contest #{resolution}: #{id} → #{status}"
           ) do
      {:ok, %{id: id, status: memory.status, resolution: resolution}}
    else
      {:error, reason} -> {:error, "Failed to resolve contest: #{inspect(reason)}"}
    end
  end

  @doc """
  Filters listed memories to bets due before `due_before` (date or datetime) and,
  when `settled` is a boolean, by whether a settlement exists.
  """
  def due_bets(memories, opts) do
    due_before = Acs.Memory.parse_due_at(opts[:due_before])
    settled = opts[:settled]

    Enum.filter(memories, fn m ->
      record = decode(m.record_json)

      m.kind == "bet" and
        due_ok?(record, due_before) and
        (not is_boolean(settled) or is_map(record["settlement"]) == settled)
    end)
  end

  defp due_ok?(_record, nil), do: true

  defp due_ok?(record, %DateTime{} = before) do
    case Acs.Memory.parse_due_at(record["due_at"]) do
      %DateTime{} = due -> DateTime.compare(due, before) != :gt
      nil -> false
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  defp fetch(id, org) when is_binary(id) and id != "" do
    case Indexer.get_memory(id, org) do
      nil -> {:error, "Memory not found: #{id}"}
      row -> {:ok, row, id}
    end
  end

  defp fetch(_, _), do: {:error, "memory_id is required"}

  defp require_kind(%{kind: kind}, kind), do: :ok
  defp require_kind(%{kind: other}, kind), do: {:error, "Memory is a #{other}, not a #{kind}"}

  defp require_record(row) do
    if Acs.Memory.record_kind?(row.kind),
      do: :ok,
      else: {:error, "Memory is a #{row.kind}, not a record (ledger, cursor, bet)"}
  end

  defp authorize(args, row) do
    ctx = Abac.from_args(args)

    if Abac.creator?(ctx, row) or Abac.can_edit?(ctx, row),
      do: :ok,
      else: {:error, "Access denied: only the record's author or an editor can do this"}
  end

  defp not_settled(%{"settlement" => %{}}), do: {:error, "Bet is already settled"}
  defp not_settled(_), do: :ok

  defp open_contest(record) do
    if Acs.Memory.RecordVerifier.open_contest?(record),
      do: {:ok, record["contest"]},
      else: {:error, "Record has no open contest"}
  end

  defp one_of(value, allowed, name) do
    if value in allowed,
      do: {:ok, value},
      else: {:error, "#{name} must be one of: #{Enum.join(allowed, ", ")}"}
  end

  defp required(value, name) do
    if is_binary(value) and String.trim(value) != "",
      do: {:ok, String.trim(value)},
      else: {:error, "#{name} is required"}
  end

  defp evidence(value) do
    items =
      case value do
        list when is_list(list) ->
          list

        json when is_binary(json) ->
          case Jason.decode(json) do
            {:ok, list} when is_list(list) -> list
            _ -> nil
          end

        _ ->
          nil
      end

    valid? =
      is_list(items) and items != [] and
        Enum.all?(items, fn i ->
          is_map(i) and i["type"] in Acs.Memory.evidence_types() and is_binary(i["ref"]) and
            i["ref"] != ""
        end)

    if valid?,
      do: {:ok, items},
      else:
        {:error,
         "evidence must be a non-empty list of {type, ref}; type one of: " <>
           Enum.join(Acs.Memory.evidence_types(), ", ")}
  end

  defp revise(id, patch, args, message) do
    case Store.revise(id, patch,
           org: Acs.Org.current(),
           actor: actor(args),
           source: "mcp",
           message: message
         ) do
      {:ok, %{memory: memory}} -> {:ok, memory}
      {:error, reason} -> {:error, "Failed to update record: #{inspect(reason)}"}
    end
  end

  defp close_user_task(nil, _args), do: :ok

  defp close_user_task(slug, args) do
    # Best effort: the assignee or a higher clearance can close it; otherwise it
    # stays open for the human to dismiss.
    _ =
      Acs.UserTasks.resolve(slug, actor_id(args), "done",
        viewer_sort_order: args["_auth_authority_sort_order"]
      )

    :ok
  end

  defp actor(args) do
    id = actor_id(args)
    %{type: if(String.contains?(id, "@"), do: "user", else: "developer_key"), id: id}
  end

  defp actor_id(args), do: args["_auth_attribution"] || args["_auth_agent_id"] || "unknown"

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp decode(nil), do: %{}

  defp decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end
end
