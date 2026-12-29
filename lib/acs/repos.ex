defmodule Acs.Repos do
  @moduledoc """
  Repo identity for multi-repo org knowledge.

  A `repo` is a project / repository name (e.g. `steward_acs`, `acme-web`).
  It is a **declared name**, not inferred from scope paths. Agents read it from
  the `Repo: <name>` line in their own checkout's `AGENTS_STEWARD.md` and pass it
  on the first `lock_file`; the task and session carry it from there. A server
  used for a single repo can set `:coding_repo` / `ACS_CODING_REPO` as a fallback.

  Rules:
  - `nil` repo = org-wide knowledge (not scoped to any repo).
  - Saves stamp `repo` on memories/skills/specs when known; `nil` otherwise.
  - Retrieval blends current-repo results first, org-wide second, other
    repos last (labeled `repo:` when from a different repo).
  """

  @doc """
  Repo from configuration (`:steward_acs, :coding_repo` or `ACS_CODING_REPO`).
  """
  @spec configured_repo() :: String.t() | nil
  def configured_repo do
    Application.get_env(:steward_acs, :coding_repo)
    |> case do
      value when is_binary(value) and value != "" -> normalize(value)
      _ -> System.get_env("ACS_CODING_REPO") |> normalize_if_present()
    end
  end

  @doc """
  Fallback repo when neither the task nor the session names one: the server's
  explicit configuration, else `nil` (unknown). The server's own checkout is
  never consulted, because it says nothing about where the agent is working.
  """
  @spec repo() :: String.t() | nil
  def repo, do: configured_repo()

  @doc "Human-readable guidance about the agent's repo for the start call."
  @spec guidance(String.t() | nil) :: String.t()
  def guidance(repo \\ repo())

  def guidance(nil) do
    """
    Steward does not know which repo you are in yet. Read the `Repo: <name>` line in your
    checkout's AGENTS_STEWARD.md and pass it on your first lock_file call. Until then,
    knowledge you save is org-wide (repo: nil) and search covers every repo.
    """
    |> Kernel.<>(setup_offer())
    |> String.trim()
  end

  def guidance(name) do
    "You are working in repo `#{name}`. Knowledge you save is tagged `repo: #{name}`. " <>
      "Search surfaces your repo first, org-wide knowledge second, and other repos " <>
      "last (labeled `repo:` when from a different repo)."
  end

  @doc """
  What an agent should do when its checkout has no `AGENTS_STEWARD.md`: offer
  the default file and let the human choose who adds it.
  """
  @spec setup_offer(String.t() | nil) :: String.t()
  def setup_offer(repo \\ nil) do
    """
    If the checkout has no AGENTS_STEWARD.md, ask the human: "This repo has no AGENTS_STEWARD.md.
    Shall I copy Steward's default file in, or would you rather add it yourself?" The default file
    is at #{AcsWeb.McpUrls.agents_file_url(repo)} . If they want you to do it, download it to the
    repo root, set its `Repo:` line to the name they confirm, and never overwrite an existing file.
    """
  end

  @doc """
  Predicate for knowledge that belongs to a different project than `repo`.

  An item is elsewhere when it is tagged with another repo, or, if untagged,
  when its scope root or app names another repo the org has tasks in. Most
  knowledge predates repo tags, so the tag alone would miss it. With an unknown
  repo nothing is elsewhere.
  """
  @spec elsewhere_filter(String.t() | nil) :: (map() -> boolean())
  def elsewhere_filter(repo) do
    case normalize(repo) do
      nil ->
        fn _item -> false end

      repo ->
        others = MapSet.delete(task_repos(), comparable(repo))
        &elsewhere?(&1, comparable(repo), others)
    end
  end

  defp elsewhere?(item, repo, others) do
    case comparable(Map.get(item, :repo)) do
      nil ->
        roots =
          [Map.get(item, :app), repo_for_scope(Map.get(item, :scope_path))]
          |> Enum.concat(Enum.map(Map.get(item, :scope_paths) || [], &repo_for_scope/1))
          |> Enum.map(&comparable/1)

        repo not in roots and Enum.any?(roots, &MapSet.member?(others, &1))

      tagged ->
        tagged != repo
    end
  end

  defp task_repos do
    import Ecto.Query, only: [from: 2]

    from(t in Acs.Acs.Task,
      where: t.org == ^Acs.Org.current() and not is_nil(t.repo),
      distinct: true,
      select: t.repo
    )
    |> Acs.Repo.all()
    |> MapSet.new(&comparable/1)
  end

  # `house-designer` and `house_designer` are the same project.
  defp comparable(name) when is_binary(name) do
    if name = normalize(name), do: String.replace(name, "-", "_")
  end

  defp comparable(_), do: nil

  @doc """
  Normalize a repo name: trim, lowercase, collapse to slug-safe `-`/`_` chars.
  """
  @spec normalize(String.t() | nil) :: String.t() | nil
  def normalize(nil), do: nil

  def normalize(name) when is_binary(name) do
    name
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9._-]+/, "-")
    |> then(&if(&1 == "", do: nil, else: &1))
  end

  @doc """
  Infer repo from a file path, mirroring `Acs.ClaimContext`'s app detection:
  the path segment immediately before `lib/`. Falls back to `nil` (org-wide)
  rather than inventing a repo, unless it is the well-known default app.
  """
  @spec repo_for_file_path(String.t() | nil) :: String.t() | nil
  def repo_for_file_path(path) when is_binary(path) do
    parts = Path.split(path)
    lib_idx = Enum.find_index(parts, &(&1 == "lib"))

    if lib_idx && lib_idx > 0 do
      normalize(Enum.at(parts, lib_idx - 1))
    else
      nil
    end
  end

  def repo_for_file_path(_), do: nil

  @doc """
  Infer repo from a scope path: the first segment, when it looks like a
  project name (not an org/domain like `acme/sales`). Returns `nil` when
  ambiguous — never guess from `scope_path`.
  """
  @spec repo_for_scope(String.t() | nil) :: String.t() | nil
  def repo_for_scope(scope_path) when is_binary(scope_path) do
    case scope_path |> String.split("/") |> List.first() do
      nil -> nil
      first -> normalize(first)
    end
  end

  def repo_for_scope(_), do: nil

  @doc """
  All repo names currently known in the org, union of:
  - `app` values on specs entries
  - `repo` values on memories
  - first scope segment on skills

  Used for diagnostics / `list_repos`; not required for first use.
  """
  @spec list() :: [String.t()]
  def list do
    [spec_apps(), memory_repos(), skill_repos()]
    |> List.flatten()
    |> Enum.map(&normalize/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp spec_apps do
    Acs.Specs.Loader.load_all()
    |> Enum.map(& &1.app)
    |> Enum.reject(&is_nil/1)
  end

  defp memory_repos do
    {:ok, memories} = Acs.Memory.Indexer.list_memories(%{limit: 1_000})
    Enum.map(memories, & &1.repo)
  rescue
    _ -> []
  end

  defp skill_repos do
    Acs.Skills.Store.list_skills_by_scope("")
    |> Enum.flat_map(& &1.scope_paths)
    |> Enum.map(&repo_for_scope/1)
  rescue
    _ -> []
  end

  defp normalize_if_present(nil), do: nil
  defp normalize_if_present(""), do: nil
  defp normalize_if_present(value), do: normalize(value)
end
