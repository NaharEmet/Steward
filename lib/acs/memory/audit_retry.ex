defmodule Acs.Memory.AuditRetry do
  @moduledoc """
  Caps how often the background auditors retry a memory they failed to check.

  A failed check is tried `max_attempts/0` times in total, waiting 1 minute and
  then 5 minutes between tries. After the last failure the row is parked: no
  worker touches it again until `requeue/1` runs or its content changes (record
  kinds only, via the fingerprint).

  State lives in `memories.auditor_flags`, so it survives restarts. Parking for
  a failure is kept apart from a genuine "a human should look at this" verdict,
  and `requeue/1` only releases the former.
  """

  import Ecto.Query

  alias Acs.Memory.Schema
  alias Acs.Repo

  @backoff_seconds [60, 300]
  @max_attempts length(@backoff_seconds) + 1

  @retry_keys ~w(audit_attempts audit_retry_at audit_last_failure audit_gave_up
                 audit_attempt_fingerprint)
  # Set only while parked for a failure, so they go when the parking does.
  @parked_keys ~w(needs_human_review human_review_reason needs_human needs_human_reason)
  # Written by versions that parked failures without `audit_gave_up`.
  @legacy_keys ~w(audit_defer_count last_defer_reason last_defer_at audit_error_count
                  last_audit_error last_audit_error_at)

  def max_attempts, do: @max_attempts

  @doc """
  Adds one failed attempt to `flags`, parking the row on the last one.

  `fingerprint` identifies the content that was checked; attempts on different
  content start again from zero.
  """
  def record_failure(flags, reason, fingerprint \\ nil) do
    previous =
      if flags["audit_attempt_fingerprint"] == fingerprint,
        do: flags["audit_attempts"] || 0,
        else: 0

    attempts = previous + 1

    if attempts >= @max_attempts do
      give_up(flags, reason, attempts, fingerprint)
    else
      retry_at = DateTime.add(DateTime.utc_now(), Enum.at(@backoff_seconds, attempts - 1))

      flags
      |> clear()
      |> put_attempt(reason, attempts, fingerprint)
      |> Map.put("audit_retry_at", DateTime.to_iso8601(retry_at))
    end
  end

  @doc "Parks the row now, for failures that waiting will not fix."
  def give_up(flags, reason, attempts \\ @max_attempts, fingerprint \\ nil) do
    message = "Automatic check failed, stopped after #{attempts} tries: #{describe(reason)}"

    flags
    |> clear()
    |> put_attempt(reason, attempts, fingerprint)
    |> Map.merge(%{
      "audit_gave_up" => true,
      "needs_human_review" => true,
      "human_review_reason" => message
    })
  end

  @doc "True when the row was parked because its checks kept failing."
  def gave_up?(%{"audit_gave_up" => true}), do: true
  def gave_up?(%{"audit_verdict" => _}), do: false

  def gave_up?(%{"human_review_reason" => "LLM providers unavailable after max retries"}),
    do: true

  def gave_up?(%{"last_audit_error" => "Max retries exceeded"}), do: true
  def gave_up?(_), do: false

  @doc "True while the row is parked or waiting out its backoff."
  def blocked?(flags, fingerprint \\ nil, now \\ DateTime.utc_now()) do
    cond do
      flags["audit_attempt_fingerprint"] != fingerprint -> false
      gave_up?(flags) -> true
      true -> waiting?(flags["audit_retry_at"], now)
    end
  end

  @doc "Removes all failure state, leaving genuine verdicts and flags alone."
  def clear(flags) do
    if gave_up?(flags),
      do: Map.drop(flags, @retry_keys ++ @parked_keys ++ @legacy_keys),
      else: Map.drop(flags, @retry_keys)
  end

  @doc """
  Puts everything that failed back in the queue and wakes the auditors.

  Takes an org, or `:all`. Returns the number of memories released. Specs and
  skills keep their failures in the auditors' memory, so those are only told to
  forget them.
  """
  def requeue(org) do
    rows =
      from(m in Schema,
        where: m.status in ["proposed", "approved"] and not is_nil(m.auditor_flags),
        select: {m.id, m.auditor_flags}
      )
      |> scope(org)
      |> Repo.all()

    released =
      Enum.count(rows, fn {id, json} ->
        flags = decode(json)

        if gave_up?(flags) or is_binary(flags["audit_retry_at"]) do
          write(id, clear(flags))
          true
        end
      end)

    Acs.IdleTracker.touch()
    Acs.Memory.Auditor.trigger_audit()
    Acs.Memory.RecordVerifier.trigger()
    Acs.Specs.Auditor.forget_audited(org)
    Acs.Skills.Auditor.forget_audited(org)

    released
  end

  @doc "Writes `flags` straight to the row."
  def write(storage_id, flags) do
    json = if map_size(flags) == 0, do: nil, else: Jason.encode!(flags)

    from(m in Schema, where: m.id == ^storage_id)
    |> Repo.update_all(
      set: [
        auditor_flags: json,
        updated_at: DateTime.utc_now() |> DateTime.truncate(:second)
      ]
    )

    :ok
  end

  defp scope(query, :all), do: query
  defp scope(query, org) when is_binary(org), do: where(query, [m], m.org == ^org)

  defp put_attempt(flags, reason, attempts, fingerprint) do
    flags =
      Map.merge(flags, %{"audit_attempts" => attempts, "audit_last_failure" => describe(reason)})

    if fingerprint, do: Map.put(flags, "audit_attempt_fingerprint", fingerprint), else: flags
  end

  defp waiting?(retry_at, now) when is_binary(retry_at) do
    case DateTime.from_iso8601(retry_at) do
      {:ok, at, _} -> DateTime.compare(now, at) == :lt
      _ -> false
    end
  end

  defp waiting?(_, _), do: false

  defp describe(reason) when is_binary(reason), do: String.slice(reason, 0, 500)
  defp describe(reason), do: reason |> inspect() |> String.slice(0, 500)

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = flags} -> flags
      _ -> %{}
    end
  end
end
