defmodule Acs.Memory.AuditRetryTest do
  use Acs.DataCase, async: false

  alias Acs.MCP.Tools.AdminHandlers
  alias Acs.Memory.Auditor
  alias Acs.Memory.AuditRetry
  alias Acs.Memory.Schema

  defp insert!(flags, attrs \\ %{}) do
    old = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.truncate(:second)

    %Schema{
      id: "audit_retry_#{System.unique_integer([:positive])}",
      kind: "learning",
      status: "proposed",
      title: "Retry",
      content: "Content that was never checked.",
      scope_path: "product/retry",
      org: Acs.Org.current(),
      auditor_flags: Jason.encode!(flags),
      created_at: old
    }
    |> Map.merge(attrs)
    |> Repo.insert!()
  end

  defp flags(%{id: id}), do: Jason.decode!(Repo.get(Schema, id).auditor_flags || "{}")

  test "waits 1 then 5 minutes, then parks on the third failure" do
    first = AuditRetry.record_failure(%{}, :down)
    assert_in_delta seconds_until(first), 60, 2
    assert AuditRetry.blocked?(first)
    refute AuditRetry.blocked?(first, nil, DateTime.add(DateTime.utc_now(), 61))

    second = AuditRetry.record_failure(first, :down)
    assert_in_delta seconds_until(second), 300, 2

    third = AuditRetry.record_failure(second, :down)
    assert third["audit_gave_up"]
    assert third["needs_human_review"]
    assert third["human_review_reason"] =~ "after 3 tries"
    assert AuditRetry.blocked?(third, nil, DateTime.add(DateTime.utc_now(), 365, :day))
  end

  test "changed content starts again" do
    parked = AuditRetry.give_up(%{}, :down, 3, "old")

    refute AuditRetry.blocked?(parked, "new")
    assert %{"audit_attempts" => 1} = again = AuditRetry.record_failure(parked, :down, "new")
    refute again["needs_human_review"]
  end

  test "the auditor skips memories that are waiting or parked" do
    waiting = AuditRetry.record_failure(%{}, :down)
    assert Auditor.audit_skip_reason(%{auditor_flags: Jason.encode!(waiting)}) == :retry_backoff

    parked = AuditRetry.give_up(%{}, :down)
    assert Auditor.audit_skip_reason(%{auditor_flags: Jason.encode!(parked)}) == :human_review
  end

  test "retry_failed_audits releases failures and leaves human decisions and other orgs alone" do
    parked = insert!(AuditRetry.give_up(%{"keep" => 1}, :down))
    waiting = insert!(AuditRetry.record_failure(%{}, :down))

    legacy =
      insert!(%{
        "audit_error_count" => 1,
        "needs_human_review" => true,
        "human_review_reason" => "LLM providers unavailable after max retries"
      })

    human = insert!(%{"audit_verdict" => "human_review", "needs_human_review" => true})
    foreign = insert!(AuditRetry.give_up(%{}, :down), %{org: "someone-else"})

    assert {:ok, %{memories_requeued: 3}} =
             AdminHandlers.retry_failed_audits(%{"_auth_org_id" => Acs.Org.current()})

    assert flags(parked) == %{"keep" => 1}
    assert flags(waiting) == %{}
    assert flags(legacy) == %{}
    assert flags(human)["needs_human_review"]
    assert flags(foreign)["audit_gave_up"]

    for m <- [parked, waiting, legacy],
        do: assert(Auditor.audit_skip_reason(Repo.get(Schema, m.id)) == nil)

    assert AuditRetry.requeue(:all) == 1
    assert flags(foreign) == %{}
  end

  test "an audit cycle with no provider parks the memory instead of looping" do
    saved = System.get_env("ENABLED_LLM_PROVIDERS")
    System.put_env("ENABLED_LLM_PROVIDERS", "none")

    on_exit(fn ->
      if saved,
        do: System.put_env("ENABLED_LLM_PROVIDERS", saved),
        else: System.delete_env("ENABLED_LLM_PROVIDERS")
    end)

    m = insert!(%{})
    assert {:noreply, _} = Auditor.handle_cast(:trigger_audit, %{audit_in_progress: false})

    assert flags(m)["audit_gave_up"]
    {memories, _} = Auditor.fetch_auditable_memories()
    refute m.id in Enum.map(memories, & &1.id)
  end

  test "specs and skills auditors forget only the requested org" do
    specs = %{audited: MapSet.new([{"a", "app", "x"}, {"b", "app", "x"}])}
    skills = %{audited: MapSet.new([{"a", "x"}, {"b", "x"}])}

    assert {:noreply, %{audited: left}} =
             Acs.Specs.Auditor.handle_cast({:forget_audited, "a"}, specs)

    assert MapSet.to_list(left) == [{"b", "app", "x"}]

    assert {:noreply, %{audited: left}} =
             Acs.Skills.Auditor.handle_cast({:forget_audited, :all}, skills)

    assert MapSet.size(left) == 0
  end

  defp seconds_until(flags) do
    {:ok, at, _} = DateTime.from_iso8601(flags["audit_retry_at"])
    DateTime.diff(at, DateTime.utc_now())
  end
end
