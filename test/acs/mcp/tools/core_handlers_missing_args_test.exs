defmodule Acs.MCP.Tools.CoreHandlersMissingArgsTest do
  use ExUnit.Case, async: true

  alias Acs.MCP.Tools.CoreHandlers

  test "claim_work without task_id returns an actionable error instead of crashing" do
    assert {:error, message} = CoreHandlers.acs_claim_work(%{"agent_id" => "dev_Kate"})
    assert message =~ "claim_work requires task_id"
  end

  test "release_work names every missing argument" do
    assert {:error, message} = CoreHandlers.acs_release_work(%{})
    assert message =~ "release_work requires agent_id and task_id"
  end
end
