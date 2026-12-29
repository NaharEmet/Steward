defmodule Acs.FileLockTest do
  use Acs.DataCase, async: false

  alias Acs.Acs.FileLock
  alias Acs.MCP.Tools.CoreHandlers

  @path "lib/lock_test/file.ex"

  defp claimed_task(agent, title) do
    {:ok, task} =
      Acs.create_task(
        %{"title" => "#{title} #{System.unique_integer([:positive])}", "status" => "in_progress"},
        agent
      )

    task
  end

  defp lock_as(agent, task, path \\ @path) do
    CoreHandlers.acs_lock_file(%{
      "agent_id" => agent,
      "task_id" => task.id,
      "filePath" => path,
      "repo" => "acme",
      "repo_confirmed" => true
    })
  end

  defp expire_in(seconds) do
    at = DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)
    Repo.update_all(FileLock, set: [auto_release_at: at])
  end

  defp minutes_left do
    DateTime.diff(Repo.one!(FileLock).auto_release_at, DateTime.utc_now(), :second) / 60
  end

  setup do
    # The lock cache outlives the test's database transaction.
    org = Acs.Org.current()
    on_exit(fn -> Acs.Acs.Cache.delete_file_lock(@path, org) end)

    {:ok, task: claimed_task("lock_Alice", "first task")}
  end

  test "another agent is refused and told who holds the file", %{task: task} do
    assert {:ok, %{status: "locked"}} = lock_as("lock_Alice", task)
    assert {:error, message} = lock_as("lock_Bob", claimed_task("lock_Bob", "second task"))

    assert message =~ "lock_Alice"
    assert message =~ task.slug
    assert message =~ "min"
    assert Repo.one!(FileLock).locked_by_agent == "lock_Alice"
  end

  test "the same agent under another task is told which task holds it", %{task: task} do
    assert {:ok, _} = lock_as("lock_Alice", task)
    assert {:error, message} = lock_as("lock_Alice", claimed_task("lock_Alice", "other task"))
    assert message =~ "already holds it"
    assert message =~ task.slug
  end

  test "re-locking your own file succeeds and renews it", %{task: task} do
    assert {:ok, _} = lock_as("lock_Alice", task)
    expire_in(120)

    assert {:ok, %{status: "already_locked", file_path: @path}} = lock_as("lock_Alice", task)
    assert minutes_left() > 9
  end

  test "an expired lock does not block another agent", %{task: task} do
    assert {:ok, _} = lock_as("lock_Alice", task)
    expire_in(-5)

    assert {:ok, %{status: "locked"}} =
             lock_as("lock_Bob", claimed_task("lock_Bob", "second task"))

    assert Repo.one!(FileLock).locked_by_agent == "lock_Bob"
  end

  test "tool activity renews the locks of the current task only", %{task: task} do
    assert {:ok, _} = lock_as("lock_Alice", task)
    expire_in(120)

    Acs.touch_task_lease("lock_Bob")
    assert minutes_left() < 3

    Acs.touch_task_lease("lock_Alice")
    assert minutes_left() > 9
  end

  test "a missing repo offers the default agents file", %{task: task} do
    assert {:error, message} =
             CoreHandlers.acs_lock_file(%{
               "agent_id" => "lock_Alice",
               "task_id" => task.id,
               "file_path" => @path
             })

    assert message =~ "/agents-steward.md"
    assert message =~ "ask the human"
  end
end
