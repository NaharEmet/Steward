defmodule Mix.Tasks.Acs.Memory.ReclassifyRecords do
  use Mix.Task

  @shortdoc "Moves wrongly rejected ledger/cursor memories into record kinds for re-verification"

  @moduledoc """
  Recovers operational records (change-log entries, review cursors) the memory
  auditor rejected as "not eternal truths". Matching `rejected` rows become the
  given record kind with status `proposed`, and the record verifier checks them.

      mix acs.memory.reclassify_records --org acme --match "product ledger" --kind ledger --dry-run
      mix acs.memory.reclassify_records --org acme --match "product ledger" --kind ledger

  `--match` is a case-insensitive substring of the title or scope path. Always
  run with `--dry-run` first and check the list with the org's owners.
  """

  @switches [org: :string, match: :string, kind: :string, dry_run: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: @switches)
    org = opts[:org] || Mix.raise("--org is required")
    match = opts[:match] || Mix.raise("--match is required")
    kind = opts[:kind] || Mix.raise("--kind is required")

    unless kind in Acs.Memory.Reclassify.kinds(),
      do: Mix.raise("--kind must be one of: #{Enum.join(Acs.Memory.Reclassify.kinds(), ", ")}")

    Mix.Task.run("app.start")
    rows = Acs.Memory.Reclassify.candidates(org, match)
    Mix.shell().info("#{length(rows)} rejected memories in #{org} match #{inspect(match)}:")

    Enum.each(rows, fn row ->
      Mix.shell().info("  #{row.id}  [#{row.kind}] #{row.title}  (#{row.scope_path})")
    end)

    if opts[:dry_run] do
      Mix.shell().info("Dry run: nothing changed.")
    else
      actor = %{type: "system", id: "mix acs.memory.reclassify_records"}
      {ok, failed} = Acs.Memory.Reclassify.run(org, match, kind, actor)
      Mix.shell().info("Reclassified #{length(ok)} as #{kind}/proposed.")
      Enum.each(failed, fn {id, reason} -> Mix.shell().error("  #{id}: #{inspect(reason)}") end)
    end
  end
end
