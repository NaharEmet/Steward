defmodule Acs.Memory.RecordVerifier do
  @moduledoc """
  Verifies operational records (`ledger`, `cursor`, `bet`) against the evidence
  they cite. Runs beside `Acs.Memory.Auditor`, which never sees these kinds.

  Each proposed record whose content changed since its last check goes through:

  1. **Resolve evidence** — task ids (with completion feedback), memory ids, and
     specs/documents are looked up in the record's org. Commits, URLs and free
     text are `unverifiable`: noted, never counted as a failure. A task, memory,
     spec or document reference that does not exist is `missing`.
  2. **Consistency check** — `Acs.LLM.verify_record/3` with the
     `memory/verify_record` prompt returns `consistent | contradicted | insufficient`.
  3. **Outcome** (never `rejected`):
     - `consistent`, at least one reference resolved and none missing → `approved`.
     - `insufficient`, a missing reference, or nothing resolvable → stays
       `proposed`, flagged `needs_human`.
     - `contradicted` → stays `proposed`, `record.contest` is set and a user task
       goes to the record's author to resolve with a human.

  The verdict lives in `auditor_flags` with a `record_hash` of the title,
  content and record (minus `contest`). A row is checked again only when that
  hash changes, so a revised record is re-verified and an unchanged one is not.
  Rows with an open contest wait until it is resolved. A check that fails (LLM
  or save error) is retried under `Acs.Memory.AuditRetry`, then parked.
  """

  use GenServer
  require Logger

  import Ecto.Query

  alias Acs.LLM
  alias Acs.Memory.AuditRetry
  alias Acs.Memory.Indexer
  alias Acs.Memory.Schema
  alias Acs.Memory.Store
  alias Acs.Observability.Events
  alias Acs.Repo

  @default_interval 30_000
  @cooling_off_seconds 30
  @page_size 200
  @batch_size 50
  @max_concurrency 5
  @resolvable_types ~w(task memory spec document)
  @excerpt_chars 4_000
  @contest_due_days 3
  # Revision-ledger source; must be one Acs.Memory.Commit accepts.
  @source "auditor"
  def source, do: @source

  @actor %{type: "system", id: "record_verifier"}

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc "Runs one verification cycle now."
  def trigger, do: GenServer.cast(__MODULE__, :verify)

  def interval,
    do: Application.get_env(:steward_acs, :record_verifier_interval, @default_interval)

  @impl true
  def init(_opts) do
    Process.send_after(self(), :verify, interval())
    {:ok, %{}}
  end

  @impl true
  def handle_info(:verify, state) do
    try do
      unless Acs.IdleTracker.idle?(), do: run_cycle()
    after
      Process.send_after(self(), :verify, interval())
    end

    {:noreply, state}
  end

  @impl true
  def handle_cast(:verify, state) do
    run_cycle()
    {:noreply, state}
  end

  @doc "Verifies every pending record once. Returns `[{memory_id, outcome}]`."
  def run_cycle do
    rows = fetch_pending()

    if rows != [] do
      Events.info("record_verifier.cycle", component: "record_verifier", count: length(rows))
    end

    rows
    |> Task.async_stream(&{&1.id, verify_row(&1)},
      max_concurrency: @max_concurrency,
      timeout: :infinity
    )
    |> Enum.flat_map(fn
      {:ok, result} ->
        [result]

      {:exit, reason} ->
        Logger.error("[RecordVerifier] task exit: #{inspect(reason)}")
        []
    end)
  end

  @doc false
  def fetch_pending do
    threshold = DateTime.utc_now() |> DateTime.add(-@cooling_off_seconds, :second)
    collect(threshold, 0, [])
  end

  defp collect(threshold, offset, acc) do
    page =
      from(m in Schema,
        where:
          (m.kind in ^Acs.Memory.record_kinds() and m.status == "proposed") or
            (m.kind == "bet" and m.status == "approved"),
        order_by: [asc: m.created_at, asc: m.id],
        limit: @page_size,
        offset: ^offset
      )
      |> Repo.all()

    acc = Enum.reverse(Enum.filter(page, &pending?(&1, threshold)), acc)

    if length(page) < @page_size or length(acc) >= @batch_size,
      do: Enum.reverse(acc),
      else: collect(threshold, offset + @page_size, acc)
  end

  @doc "True when a record row needs (re-)verification."
  def pending?(row, threshold \\ DateTime.utc_now()) do
    record = decode(row.record_json)
    flags = decode(row.auditor_flags)
    hash = if is_map(record), do: record_hash(row, record)

    cond do
      not is_map(record) -> false
      open_contest?(record) -> false
      # Approved bets come back only to check a settlement.
      row.status == "approved" and not is_map(record["settlement"]) -> false
      Map.get(flags, "record_hash") == hash -> false
      AuditRetry.blocked?(flags, hash) -> false
      is_nil(row.created_at) -> true
      true -> DateTime.compare(to_datetime(row.created_at), threshold) == :lt
    end
  end

  @doc """
  Verifies one record row and applies the outcome.

  `check` is the consistency check (`Acs.LLM.verify_record/3` by default) and
  is a seam for tests.
  """
  def verify_row(%Schema{} = row, check \\ &LLM.verify_record/3) do
    case check_row(row, check) do
      {:error, reason} = error ->
        note_failure(row, reason)
        error

      outcome ->
        outcome
    end
  end

  defp check_row(row, check) do
    record = decode(row.record_json)
    public_id = Indexer.public_id(row.id, row.org)

    Acs.Org.with_current(row.org, fn ->
      settlement_evidence =
        case record["settlement"] do
          %{"evidence" => items} when is_list(items) -> items
          _ -> []
        end

      evidence = resolve_evidence(List.wrap(record["evidence"]) ++ settlement_evidence, row.org)

      payload = %{
        "kind" => row.kind,
        "title" => row.title,
        "content" => row.content,
        "record" => Map.delete(record, "contest")
      }

      case check.(public_id, payload, evidence) do
        {:ok, verdict} ->
          apply_outcome(row, public_id, record, evidence, verdict)

        {:error, reason} ->
          {:error, reason}
      end
    end)
  rescue
    e -> {:error, e}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # Without this the row stays pending and is paid for again every cycle.
  defp note_failure(row, reason) do
    flags =
      from(m in Schema, where: m.id == ^row.id, select: m.auditor_flags)
      |> Repo.one()
      |> decode()
      |> AuditRetry.record_failure(reason, record_hash(row, decode(row.record_json)))

    AuditRetry.write(row.id, flags)

    Logger.warning(
      "[RecordVerifier] #{row.id}: try #{flags["audit_attempts"]}/#{AuditRetry.max_attempts()} failed" <>
        if(flags["audit_gave_up"], do: ", giving up", else: "") <> ": #{inspect(reason)}"
    )
  rescue
    e -> Logger.error("[RecordVerifier] #{row.id}: #{Exception.message(e)}")
  end

  # ── Evidence ───────────────────────────────────────────────────────────

  @doc false
  def resolve_evidence(items, org) when is_list(items) do
    Enum.map(items, fn item ->
      type = item["type"]
      ref = item["ref"]
      base = %{"type" => type, "ref" => ref}

      if type in @resolvable_types do
        case resolve(type, ref, org) do
          {:ok, text} -> Map.merge(base, %{"status" => "resolved", "text" => excerpt(text)})
          :missing -> Map.put(base, "status", "missing")
        end
      else
        Map.put(base, "status", "unverifiable")
      end
    end)
  end

  def resolve_evidence(_, _), do: []

  defp resolve("task", ref, _org) do
    case Acs.Acs.get_task(ref) do
      nil ->
        :missing

      task ->
        feedback =
          from(f in Acs.Acs.TaskCompletionFeedback,
            where: f.task_id == ^task.id,
            select: f.learned_for_agents
          )
          |> Repo.all()
          |> Enum.reject(&blank?/1)

        {:ok,
         Enum.join(
           [
             "Task #{task.slug}: #{task.title}",
             "Status: #{task.status}",
             task.description,
             if(feedback != [], do: "Completion notes: " <> Enum.join(feedback, "\n"))
           ]
           |> Enum.reject(&blank?/1),
           "\n"
         )}
    end
  end

  defp resolve("memory", ref, org) do
    case Indexer.get_memory(ref, org) do
      nil -> :missing
      m -> {:ok, "#{m.kind} (#{m.status}): #{m.title}\n#{m.content}\n#{m.record_json}"}
    end
  end

  defp resolve(type, ref, _org) when type in ~w(spec document) and is_binary(ref) do
    with [app, path] <- String.split(String.trim(ref, "/"), "/", parts: 2),
         {:ok, entry} <- Acs.Specs.Loader.load(app, path) do
      {:ok, entry_text(entry)}
    else
      _ -> :missing
    end
  rescue
    _ -> :missing
  end

  defp resolve(_, _, _), do: :missing

  defp entry_text(entry) do
    entry
    |> Map.take([:title, :purpose, :content, :invariants, :workflows])
    |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end)
    |> Enum.map_join("\n", fn {k, v} -> "#{k}: #{if is_binary(v), do: v, else: inspect(v)}" end)
  end

  # ── Outcome ────────────────────────────────────────────────────────────

  defp apply_outcome(row, public_id, record, evidence, verdict) do
    statuses = Enum.map(evidence, & &1["status"])
    resolved? = "resolved" in statuses
    missing? = "missing" in statuses
    llm_verdict = verdict["verdict"]

    flags =
      row.auditor_flags
      |> decode()
      |> AuditRetry.clear()
      |> Map.merge(%{
        "record_verdict" => llm_verdict,
        "record_reasoning" => verdict["reasoning"],
        "record_evidence" => Enum.map(evidence, &Map.delete(&1, "text")),
        "record_hash" => record_hash(row, record),
        "record_checked_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      })

    cond do
      llm_verdict == "contradicted" and resolved? ->
        contest(row, public_id, record, verdict, flags)

      llm_verdict == "consistent" and resolved? and not missing? and row.status == "approved" ->
        write_flags(row.id, flags)
        :approved

      llm_verdict == "consistent" and resolved? and not missing? ->
        with {:ok, _} <-
               Store.transition(public_id, "approved",
                 org: row.org,
                 actor: @actor,
                 source: @source,
                 message: "Record verifier: evidence supports #{public_id}",
                 metadata: %{auditor_flags: flags}
               ) do
          write_flags(row.id, flags)
          :approved
        end

      true ->
        reason =
          cond do
            missing? -> "cited evidence not found"
            not resolved? -> "no evidence the server can read"
            true -> verdict["reasoning"] || "evidence does not settle the record"
          end

        write_flags(
          row.id,
          Map.merge(flags, %{"needs_human" => true, "needs_human_reason" => reason})
        )

        :needs_human
    end
  end

  defp contest(row, public_id, record, verdict, flags) do
    author = author(row)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    reason = verdict["reasoning"] || "evidence contradicts the record"

    user_task =
      case Acs.UserTasks.create(
             %{
               "title" => "Resolve contested #{row.kind}: #{row.title}",
               "description" =>
                 "The record verifier found the evidence for memory #{public_id} contradicts it: " <>
                   reason <>
                   "\nConflicts: " <>
                   Enum.join(List.wrap(verdict["conflicts"]), "; ") <>
                   "\nDecide with the team, then call resolve_record_contest.",
               "assignee" => author,
               "due_at" => DateTime.add(now, @contest_due_days * 86_400, :second),
               "remind_at" => now
             },
             author,
             org: row.org
           ) do
        {:ok, task} ->
          task.slug

        {:error, reason} ->
          Logger.warning("[RecordVerifier] user task: #{inspect(reason)}")
          nil
      end

    contest = %{
      "reason" => reason,
      "conflicts" => List.wrap(verdict["conflicts"]),
      "raised_at" => DateTime.to_iso8601(now),
      "raised_by" => "record_verifier",
      "user_task" => user_task
    }

    with {:ok, _} <-
           Store.revise(public_id, %{"record" => Map.put(record, "contest", contest)},
             org: row.org,
             actor: @actor,
             source: @source,
             message: "Record verifier: evidence contradicts #{public_id}",
             metadata: %{auditor_flags: flags}
           ) do
      write_flags(row.id, Map.put(flags, "contested", true))
      :contested
    end
  end

  defp write_flags(storage_id, flags), do: AuditRetry.write(storage_id, flags)

  # ── Helpers ────────────────────────────────────────────────────────────

  @doc "True when the record carries a contest with no resolution yet."
  def open_contest?(%{"contest" => %{} = c}), do: blank?(c["resolved_at"])
  def open_contest?(_), do: false

  @doc false
  def record_hash(row, record) do
    [row.title, row.content, Map.delete(record, "contest")]
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp author(row) do
    case decode(row.created_by_json) do
      %{"id" => id} when is_binary(id) and id not in ["", "unknown"] -> id
      _ -> row.created_by_agent || "unknown"
    end
  end

  defp excerpt(text) when is_binary(text), do: String.slice(text, 0, @excerpt_chars)
  defp excerpt(_), do: ""

  defp decode(nil), do: %{}
  defp decode(""), do: %{}

  defp decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, v} -> v
      _ -> %{}
    end
  end

  defp blank?(nil), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""
  defp blank?(_), do: false

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")
end
