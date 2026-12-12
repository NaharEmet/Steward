defmodule Acs.MCP.Tools.FeedbackMemoryTitlesTest do
  use Acs.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Acs.MCP.Tools.ErrorHandlers

  defp feedback_memories do
    Repo.all(
      from m in Acs.Memory.Schema,
        where: like(m.tags_json, "%feedback%"),
        select: %{id: m.id, title: m.title, content: m.content}
    )
  end

  describe "feedback_title/2" do
    test "uses the first sentence of the content" do
      assert ErrorHandlers.feedback_title(
               "Issue",
               "lock_file failed under the worker's agent_id. The manager held the claim."
             ) == "Issue: lock_file failed under the worker's agent_id"
    end

    test "collapses whitespace and stops at the first line" do
      assert ErrorHandlers.feedback_title("Tool request", "  Add   a delegate\nflag to lock_file") ==
               "Tool request: Add a delegate"
    end

    test "truncates long headlines at a word boundary" do
      title = ErrorHandlers.feedback_title("Learning", String.duplicate("word ", 60))
      assert String.length(title) <= 100
      assert String.ends_with?(title, "word…")
    end

    test "never produces the old generic auditor-rejected titles" do
      title = ErrorHandlers.feedback_title("Learning", "Codex does not inherit .env.")
      refute String.starts_with?(title, "Key learning from task")
    end
  end

  test "feedback_memory_id differs for different content with the same title" do
    a = ErrorHandlers.feedback_memory_id("learning", "Learning: x", "one", "s")
    b = ErrorHandlers.feedback_memory_id("learning", "Learning: x", "two", "s")
    refute a == b
  end

  test "two submissions with different improvements keep both memories" do
    for text <- ["Make lock_file explain rollbacks.", "Add plan as a document type."] do
      assert {:ok, _} =
               ErrorHandlers.acs_submit_task_feedback(%{
                 "agent_id" => "titles-agent",
                 "improvements" => text
               })
    end

    titles = feedback_memories() |> Enum.map(& &1.title)
    assert "Improvement request: Make lock_file explain rollbacks" in titles
    assert "Improvement request: Add plan as a document type" in titles
    refute Enum.any?(titles, &String.starts_with?(&1, "Guidance packet rated"))
  end
end
