defmodule Acs.Memory do
  @moduledoc """
  Represents a single ACS Memory entry.

  Memories are stored as YAML files in priv/acs_memory/ organized
  by application/component scope. This struct handles parsing,
  validation, and serialization.
  """

  @kind_types ~w(observation learning warning pattern bug decision invariant axiom
                 context status work_note activity ledger cursor bet)
  @status_types Acs.Governance.Status.primary_statuses() ++ ~w(stale archived parse_error)
  @valid_verification_statuses ~w(proposed approved rejected)

  @auditable_kinds ~w(observation learning warning pattern bug decision invariant axiom)
  @embeddable_kinds ~w(observation learning warning pattern bug decision invariant axiom
                       work_note ledger bet)

  # Operational records: dated, evidence-backed entries (change ledger, review
  # cursor, time-based bet). The eternal-truth auditor never sees them; the
  # RecordVerifier checks them against the evidence they cite instead.
  @record_kinds ~w(ledger cursor bet)
  @evidence_types ~w(task memory document spec commit url text)
  @ledger_decisions ~w(proposed accepted declined)
  @bet_outcomes ~w(won lost void)

  @slug_cleanup_regex ~r/[^a-z0-9]+/

  @origin_types ~w(coding_agent chat_agent system imported)

  defstruct [
    :id,
    :kind,
    :status,
    :title,
    :summary,
    :content,
    :scope_path,
    :importance,
    :audience,
    :repo,
    :origin,
    :tags,
    :triggers,
    :failure_modes,
    :related_memories,
    :verification,
    :revalidation,
    :created_by,
    :team,
    :project,
    :visibility,
    :org,
    :authority_sort_order,
    :record,
    :created_at,
    :updated_at
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          kind: String.t(),
          status: String.t(),
          title: String.t(),
          # intentionally optional — not validated
          summary: String.t() | nil,
          content: String.t(),
          scope_path: String.t(),
          importance: non_neg_integer(),
          audience: String.t() | nil,
          repo: String.t() | nil,
          origin: String.t() | nil,
          tags: [String.t()],
          triggers: [String.t()],
          failure_modes: [String.t()],
          related_memories: [String.t()],
          verification: map(),
          revalidation: map(),
          created_by: map(),
          team: String.t() | nil,
          project: String.t() | nil,
          visibility: String.t(),
          org: String.t() | nil,
          authority_sort_order: integer() | nil,
          record: map() | nil,
          created_at: String.t(),
          updated_at: String.t()
        }

  @doc """
  Creates a new Memory struct from validated attributes.
  """
  def new(attrs \\ %{}) do
    kind = attrs["kind"] || "observation"

    default_status =
      cond do
        # Records always wait for the record verifier.
        kind in @record_kinds -> "proposed"
        kind in @auditable_kinds -> if(auditor_enabled?(), do: "proposed", else: "approved")
        true -> "approved"
      end

    struct(__MODULE__, %{
      id: attrs["id"] || generate_id(attrs),
      kind: kind,
      status: attrs["status"] || default_status,
      title: attrs["title"] || "",
      summary: attrs["summary"],
      content: attrs["content"] || "",
      scope_path: attrs["scope_path"] || "",
      importance: attrs["importance"] || 3,
      audience: attrs["audience"],
      repo: Acs.Repos.normalize(attrs["repo"]),
      origin: attrs["origin"] || default_origin(attrs["audience"]),
      tags: attrs["tags"] || [],
      triggers: attrs["triggers"] || [],
      failure_modes: attrs["failure_modes"] || [],
      related_memories: attrs["related_memories"] || [],
      verification:
        attrs["verification"] ||
          %{
            "status" => "proposed",
            "approved_by" => nil,
            "approved_at" => nil
          },
      revalidation:
        attrs["revalidation"] ||
          %{
            "interval_days" => 30,
            "last_checked_at" => nil
          },
      created_by:
        attrs["created_by"] ||
          %{
            "type" => "agent",
            "id" => "unknown"
          },
      team: attrs["team"],
      project: attrs["project"],
      visibility: attrs["visibility"] || "org",
      org: attrs["org"] || Acs.Org.current(),
      authority_sort_order: attrs["authority_sort_order"],
      record: attrs["record"],
      created_at:
        attrs["created_at"] || get_in(attrs, ["timestamps", "created_at"]) ||
          DateTime.utc_now() |> DateTime.to_iso8601(),
      updated_at:
        attrs["updated_at"] || get_in(attrs, ["timestamps", "updated_at"]) ||
          DateTime.utc_now() |> DateTime.to_iso8601()
    })
  end

  @doc """
  Validates a Memory map. Returns :ok or {:error, reasons}.
  """
  def validate(memory_map) when is_map(memory_map) do
    errors = []

    errors =
      if is_nil(memory_map["id"]) or memory_map["id"] == "",
        do: ["Missing required field: id" | errors],
        else: errors

    errors =
      if is_nil(memory_map["kind"]) or memory_map["kind"] == "",
        do: ["Missing required field: kind" | errors],
        else: errors

    errors =
      if memory_map["kind"] && memory_map["kind"] != "" && memory_map["kind"] not in @kind_types,
        do: [
          "Invalid kind '#{memory_map["kind"]}'. Must be one of: #{Enum.join(@kind_types, ", ")}"
          | errors
        ],
        else: errors

    errors =
      if memory_map["status"] == "", do: ["Missing required field: status" | errors], else: errors

    errors =
      if memory_map["status"] && memory_map["status"] != "" &&
           memory_map["status"] not in @status_types,
         do: [
           "Invalid status '#{memory_map["status"]}'. Must be one of: #{Enum.join(@status_types, ", ")}"
           | errors
         ],
         else: errors

    errors =
      if is_nil(memory_map["title"]) or memory_map["title"] == "",
        do: ["Missing required field: title" | errors],
        else: errors

    errors =
      if is_nil(memory_map["scope_path"]) or memory_map["scope_path"] == "",
        do: ["Missing required field: scope_path" | errors],
        else: errors

    errors =
      case memory_map["scope_path"] do
        sp when is_binary(sp) ->
          cond do
            String.contains?(sp, "..") ->
              ["scope_path must not contain '..'" | errors]

            String.starts_with?(sp, "/") ->
              ["scope_path must be a relative path" | errors]

            true ->
              errors
          end

        _ ->
          errors
      end

    errors =
      cond do
        is_nil(memory_map["importance"]) ->
          ["Missing required field: importance" | errors]

        !is_integer(memory_map["importance"]) ->
          ["importance must be an integer, got: #{inspect(memory_map["importance"])}" | errors]

        memory_map["importance"] < 1 or memory_map["importance"] > 5 ->
          ["importance must be between 1 and 5, got: #{memory_map["importance"]}" | errors]

        true ->
          errors
      end

    errors =
      if memory_map["verification"] && memory_map["verification"]["status"] &&
           memory_map["verification"]["status"] not in @valid_verification_statuses,
         do: ["Invalid verification status: #{memory_map["verification"]["status"]}" | errors],
         else: errors

    errors = validate_record(memory_map["kind"], memory_map["record"], errors)

    if errors == [], do: :ok, else: {:error, Enum.reverse(errors)}
  end

  def validate(_), do: {:error, ["Memory must be a map"]}

  # Record kinds must carry a `record` map with evidence; other kinds must not.
  defp validate_record(kind, record, errors) when kind in @record_kinds do
    if is_map(record) do
      errors
      |> validate_evidence(record["evidence"])
      |> validate_record_fields(kind, record)
    else
      ["#{kind} memories require a record map (with evidence)" | errors]
    end
  end

  defp validate_record(_kind, nil, errors), do: errors

  defp validate_record(kind, _record, errors),
    do: [
      "record is only allowed on #{Enum.join(@record_kinds, "/")} memories, not #{kind}" | errors
    ]

  defp validate_evidence(errors, [_ | _] = evidence) do
    bad = Enum.reject(evidence, &valid_evidence?/1)

    if bad == [],
      do: errors,
      else: [
        "record.evidence items need type (#{Enum.join(@evidence_types, ", ")}) and a non-empty ref"
        | errors
      ]
  end

  defp validate_evidence(errors, _),
    do: ["record.evidence must be a non-empty list of {type, ref}" | errors]

  defp valid_evidence?(%{"type" => type, "ref" => ref})
       when type in @evidence_types and is_binary(ref),
       do: String.trim(ref) != ""

  defp valid_evidence?(_), do: false

  defp validate_record_fields(errors, "ledger", record) do
    errors
    |> require_record_string(record, "subject", "ledger")
    |> then(fn errs ->
      case record["decision"] do
        nil ->
          errs

        d when d in @ledger_decisions ->
          errs

        d ->
          ["record.decision '#{d}' must be one of: #{Enum.join(@ledger_decisions, ", ")}" | errs]
      end
    end)
  end

  defp validate_record_fields(errors, "cursor", record) do
    errors
    |> require_record_string(record, "subject", "cursor")
    |> require_record_string(record, "position", "cursor")
  end

  defp validate_record_fields(errors, "bet", record) do
    errors =
      errors
      |> require_record_string(record, "settle_by", "bet")
      |> require_record_string(record, "due_at", "bet")

    errors =
      case record["due_at"] do
        d when is_binary(d) and d != "" ->
          if parse_due_at(d),
            do: errors,
            else: ["record.due_at must be ISO8601 (date or datetime)" | errors]

        _ ->
          errors
      end

    case record["settlement"] do
      nil ->
        errors

      %{"outcome" => o} when o in @bet_outcomes ->
        errors

      _ ->
        ["record.settlement.outcome must be one of: #{Enum.join(@bet_outcomes, ", ")}" | errors]
    end
  end

  defp require_record_string(errors, record, field, kind) do
    case record[field] do
      v when is_binary(v) and v != "" -> errors
      _ -> ["#{kind} record requires #{field}" | errors]
    end
  end

  @doc """
  Parses a bet `due_at` (ISO8601 datetime or date) to a UTC DateTime.
  A bare date is due at the end of that day (UTC). Returns nil when unparseable.
  """
  @spec parse_due_at(term()) :: DateTime.t() | nil
  def parse_due_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        dt

      _ ->
        case Date.from_iso8601(value) do
          {:ok, date} -> DateTime.new!(date, ~T[23:59:59], "Etc/UTC")
          _ -> nil
        end
    end
  end

  def parse_due_at(_), do: nil

  @doc """
  Converts a Memory struct to a map suitable for YAML serialization.
  """
  def to_yaml_map(%__MODULE__{} = memory) do
    %{
      "id" => memory.id,
      "kind" => memory.kind,
      "status" => memory.status,
      "title" => memory.title,
      "scope_path" => memory.scope_path,
      "summary" => memory.summary,
      "content" => memory.content,
      "importance" => memory.importance,
      "audience" => memory.audience,
      "repo" => memory.repo,
      "origin" => memory.origin,
      "tags" => memory.tags,
      "triggers" => memory.triggers,
      "failure_modes" => memory.failure_modes,
      "related_memories" => memory.related_memories,
      "verification" => memory.verification,
      "revalidation" => memory.revalidation,
      "created_by" => memory.created_by,
      "team" => memory.team,
      "project" => memory.project,
      "visibility" => memory.visibility,
      "org" => memory.org,
      "authority_sort_order" => memory.authority_sort_order,
      "created_at" => memory.created_at,
      "updated_at" => memory.updated_at
    }
    # Only present when set, so snapshot hashes of existing memories are unchanged.
    |> then(fn map -> if memory.record, do: Map.put(map, "record", memory.record), else: map end)
  end

  @doc """
  Derives scope_path from a file path.
  e.g., "priv/acs_memory/agent_coordination_system/cache/invalidation.yaml"
  → "agent_coordination_system/cache/invalidation"
  e.g., "vault/team/project/memory_id.md"
  → "team/project/memory_id"
  """
  def derive_scope_from_path(file_path) do
    path =
      file_path
      |> String.replace_prefix("priv/acs_memory/", "")
      |> String.replace_suffix(".yaml", "")
      |> String.replace_suffix(".yml", "")
      |> String.replace_suffix(".md", "")

    path
  end

  @doc """
  Generates a deterministic memory ID from kind, title, scope_path, and repo.

  `repo` is folded into the hash suffix so the same title at the same scope
  in different repos gets distinct IDs (common file/module names collide
  across repos).
  """
  def generate_id(attrs) do
    kind = attrs["kind"] || "memory"
    title = attrs["title"] || "untitled"
    scope = attrs["scope_path"] || "global"
    repo = Acs.Repos.normalize(attrs["repo"])

    title_slug =
      title
      |> String.downcase()
      |> String.replace(@slug_cleanup_regex, "_")
      |> String.trim("_")
      |> String.slice(0, 40)

    # Hash scope_path + repo to get a short, consistent suffix. Keep the
    # legacy hash (scope only) when repo is nil so existing IDs stay stable.
    id_source = if repo, do: "#{scope}|#{repo}", else: scope
    scope_hash = :crypto.hash(:md5, id_source) |> Base.encode16() |> String.slice(0, 8)

    "#{kind}_#{title_slug}_#{scope_hash}"
  end

  defp default_origin("coding"), do: "coding_agent"
  defp default_origin("chat"), do: "chat_agent"
  defp default_origin(_), do: nil

  @doc false
  def origin_types, do: @origin_types
  @doc false
  def kind_types, do: @kind_types
  @doc false
  def status_types, do: @status_types
  @doc false
  def auditable_kinds, do: @auditable_kinds
  @doc false
  def embeddable_kinds, do: @embeddable_kinds
  @doc false
  defp auditor_enabled?, do: Application.get_env(:steward_acs, :memory_auditor_enabled, true)

  def record_kinds, do: @record_kinds
  @doc false
  def evidence_types, do: @evidence_types
  @doc "True for operational record kinds (ledger, cursor, bet)."
  def record_kind?(kind), do: kind in @record_kinds
end
