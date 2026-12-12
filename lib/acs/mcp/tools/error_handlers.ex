defmodule Acs.MCP.Tools.ErrorHandlers do
  @moduledoc """
  Handles error-management MCP tools: feedback, error traces, and tasks.

  ## Purpose

  Implements handler functions for submitting task feedback (which
  auto-generates knowledge memories), listing/acknowledging/resolving
  error traces, and creating investigation tasks from error patterns.

  ## Key Functions

  - `acs_submit_task_feedback/1` — Submits task feedback and generates
    knowledge memories from learnings, issues, and suggestions
  - `list_error_traces/1` — Lists error traces with optional filters
    (status, service, component, count)
  - `ack_error_trace/1` — Acknowledges an error trace for investigation
  - `resolve_error_trace/1` — Marks an error trace as resolved
  - `create_task_from_error_trace/1` — Creates an ACS task from an error
    trace for investigation
  """
  alias Acs.Acs.TaskCompletionFeedback, as: FeedbackSchema

  import Ecto.Query, only: [from: 2]
  require Logger

  def acs_submit_task_feedback(args) do
    agent_id = args["_auth_agent_id"] || args["agent_id"]
    org = Acs.Org.current()

    case resolve_feedback_task_id(args) do
      {:error, reason} ->
        {:error, reason}

      {:ok, args} ->
        insert_task_feedback(args, agent_id, org)
    end
  end

  # Explicit task_id must exist in the current org (tenant isolation).
  # No task_id → standalone feedback. task_id stays nil: the column carries a
  # foreign key to acs_tasks, so any synthetic id would violate the constraint.
  defp resolve_feedback_task_id(%{"task_id" => task_id} = args)
       when is_binary(task_id) and task_id != "" do
    case Acs.Acs.get_task(task_id) do
      nil -> {:error, "Task not found"}
      task -> {:ok, Map.put(args, "task_id", task.id)}
    end
  end

  defp resolve_feedback_task_id(args) do
    {:ok, Map.put(args, "task_id", nil)}
  end

  defp insert_task_feedback(args, agent_id, org) do
    task_id = args["task_id"]

    changeset =
      %FeedbackSchema{}
      |> FeedbackSchema.changeset(%{
        task_id: task_id,
        agent_id: agent_id,
        org: org,
        learned_for_agents: args["learned_for_agents"],
        most_time_consuming: args["had_issues"] || args["most_time_consuming"],
        improvements_needed: args["improvements"] || args["improvements_needed"],
        tools_wish_list: args["tools_wish_list"],
        info_needed: args["info_needed"],
        guidance_useful: args["guidance_useful"],
        guidance_items_helpful: encode_array_field(args["guidance_items_helpful"]),
        guidance_items_confusing: encode_array_field(args["guidance_items_confusing"]),
        guidance_missing: args["guidance_missing"]
      })

    case Acs.Repo.insert(changeset) do
      {:ok, feedback} ->
        generate_memories_from_feedback(feedback, args)

        Acs.Observability.AgentOps.log_feedback(
          agent_id: agent_id,
          org: org,
          audience: args["_auth_audience"],
          task_id: task_id,
          guidance_useful: args["guidance_useful"],
          learned_for_agents: args["learned_for_agents"],
          had_issues: args["had_issues"],
          improvements: args["improvements"],
          info_needed: args["info_needed"]
        )

        {:ok,
         %{
           message: "Feedback submitted. Thanks for helping improve Steward."
         }}

      {:error, reason} ->
        {:error, "Failed to submit feedback: #{inspect(reason)}"}
    end
  end

  @doc """
  Lists error traces with optional filters.
  """
  def list_error_traces(args) do
    Logger.info("[ErrorHandlers] list_error_traces with args: #{inspect(args)}")

    opts =
      []
      |> maybe_put_option(:status, args["status"])
      |> maybe_put_option(:service, args["service"])
      |> maybe_put_option(:component, args["component"])
      |> maybe_put_option(:min_count, args["min_count"])
      |> maybe_put_option(:limit, args["limit"])

    traces = Acs.MCP.ErrorTrace.list_traces(opts)
    slug_by_id = task_slug_by_id(Enum.map(traces, & &1.task_id))

    formatted =
      Enum.map(traces, fn t ->
        %{
          id: t.id,
          timestamp: t.timestamp,
          service: t.service,
          component: t.component,
          message_pattern: t.message_pattern,
          sample_message: t.sample_message,
          count: t.count,
          status: t.status,
          task_id: Map.get(slug_by_id, t.task_id),
          level: t.level,
          last_seen_at: t.last_seen_at
        }
      end)

    {:ok, %{traces: formatted, total: length(formatted)}}
  end

  # Resolve raw task UUIDs to their public slugs so agents never see DB ids.
  # Unresolvable/missing task references return nil instead of the internal id.
  defp task_slug_by_id(task_ids) when is_list(task_ids) do
    ids = Enum.reject(task_ids, &is_nil/1)

    if ids == [] do
      %{}
    else
      Acs.Repo.all(
        from t in Acs.Acs.Task,
          where: t.id in ^ids and t.org == ^Acs.Org.current(),
          select: {t.id, t.slug}
      )
      |> Map.new()
    end
  end

  @doc """
  Acknowledges an error trace (sets status to acknowledged).
  """
  def ack_error_trace(args) do
    trace_id = args["trace_id"]

    if is_nil(trace_id) do
      {:error, "trace_id is required"}
    else
      Logger.info("[ErrorHandlers] ack_error_trace: #{trace_id}")

      case Acs.MCP.ErrorTrace.acknowledge_trace(trace_id) do
        {:ok, trace} ->
          {:ok, %{trace_id: trace.id, status: trace.status, message: "Trace acknowledged"}}

        {:error, reason} ->
          {:error, "Failed to acknowledge trace: #{inspect(reason)}"}
      end
    end
  end

  @doc """
  Resolves an error trace (sets status to resolved).
  """
  def resolve_error_trace(args) do
    trace_id = args["trace_id"]

    if is_nil(trace_id) do
      {:error, "trace_id is required"}
    else
      Logger.info("[ErrorHandlers] resolve_error_trace: #{trace_id}")

      case Acs.MCP.ErrorTrace.resolve_trace(trace_id) do
        {:ok, trace} ->
          {:ok, %{trace_id: trace.id, status: trace.status, message: "Trace resolved"}}

        {:error, reason} ->
          {:error, "Failed to resolve trace: #{inspect(reason)}"}
      end
    end
  end

  @doc """
  Creates an ACS task from an error trace and marks the trace as tasked.
  """
  def create_task_from_error_trace(args) do
    trace_id = args["trace_id"]
    agent_id = args["agent_id"] || "error_trace_system"

    if is_nil(trace_id) do
      {:error, "trace_id is required"}
    else
      Logger.info(
        "[ErrorHandlers] create_task_from_error_trace: #{trace_id} for agent #{agent_id}"
      )

      case Acs.MCP.ErrorTrace.get_trace(trace_id) do
        nil ->
          {:error, "Error trace not found: #{trace_id}"}

        trace ->
          task_title =
            "Error: #{trace.service}/#{trace.component} - #{String.slice(trace.message_pattern, 0, 80)}"

          task_description =
            "Error pattern: #{trace.message_pattern}\n\n" <>
              "Service: #{trace.service}\n" <>
              "Component: #{trace.component}\n" <>
              "Occurrences: #{trace.count}\n" <>
              "Last seen: #{DateTime.to_iso8601(trace.last_seen_at)}\n" <>
              "Sample: #{trace.sample_message || "N/A"}"

          attrs = %{
            "title" => task_title,
            "description" => task_description,
            "file_paths" => []
          }

          case Acs.create_task(attrs, agent_id) do
            {:ok, task} ->
              Acs.MCP.ErrorTrace.mark_tasked(trace_id, task.id)
              {:ok, %{task_id: task.slug, trace_id: trace_id, status: "tasked"}}

            {:warn, task, similar} ->
              Acs.MCP.ErrorTrace.mark_tasked(trace_id, task.id)

              {:ok,
               %{task_id: task.slug, trace_id: trace_id, status: "tasked", similar_tasks: similar}}

            {:error, reason} ->
              Acs.MCP.ErrorTrace.mark_failed(trace_id, inspect(reason))
              {:error, "Failed to create task: #{inspect(reason)}"}
          end
      end
    end
  end

  defp encode_array_field(nil), do: nil
  defp encode_array_field([]), do: Jason.encode!([])
  defp encode_array_field(list) when is_list(list), do: Jason.encode!(list)
  defp encode_array_field(value), do: value

  # Each feedback field becomes its own proposed memory. The title is built
  # from the content ("Issue: lock_file failed under …") so a reviewer can
  # triage it from a list, and the id hashes scope + content so two different
  # submissions never share an id (generic titles used to collide and each new
  # submission silently overwrote the previous one).
  @feedback_fields [
    {"learned_for_agents", "learning", "Learning"},
    {"had_issues", "warning", "Issue"},
    {"improvements", "learning", "Improvement request"},
    {"tools_wish_list", "pattern", "Tool request"},
    {"info_needed", "observation", "Information gap"},
    {"guidance_missing", "observation", "Guidance gap"}
  ]

  @feedback_title_max 100

  defp generate_memories_from_feedback(_feedback, args) do
    scope_path =
      derive_scope_from_task(args["task_id"]) || "agent_coordination_system/feedback"

    for {field, kind, label} <- @feedback_fields,
        content = feedback_text(args[field]),
        content != nil do
      save_feedback_memory(kind, feedback_title(label, content), content, scope_path, args)
    end

    case feedback_list(args["guidance_items_confusing"]) do
      nil ->
        :ok

      items ->
        content = "Confusing items: #{items}"

        save_feedback_memory(
          "warning",
          "Confusing guidance: #{items}" |> truncate_title(),
          content,
          scope_path,
          args
        )
    end
  end

  defp feedback_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp feedback_text(_), do: nil

  defp feedback_list(items) when is_list(items) and items != [], do: Enum.join(items, ", ")
  defp feedback_list(_), do: nil

  @doc false
  def feedback_title(label, content) do
    headline =
      content
      |> String.split(~r/(?<=[.!?])\s+|\n/, parts: 2)
      |> hd()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()
      |> String.trim_trailing(".")

    truncate_title("#{label}: #{headline}")
  end

  defp truncate_title(title) do
    if String.length(title) <= @feedback_title_max do
      title
    else
      cut = String.slice(title, 0, @feedback_title_max - 1)

      cut =
        case String.split(cut, " ") do
          [_single] -> cut
          words -> words |> Enum.drop(-1) |> Enum.join(" ")
        end

      Regex.replace(~r/[,;:\-\s]+$/, cut, "") <> "…"
    end
  end

  @doc false
  def feedback_memory_id(kind, title, content, scope_path) do
    base = Acs.Memory.generate_id(%{"kind" => kind, "title" => title, "scope_path" => scope_path})
    hash = :crypto.hash(:md5, content) |> Base.encode16() |> String.slice(0, 6)
    "#{base}_#{hash}"
  end

  defp save_feedback_memory(kind, title, content, scope_path, args) do
    org = Acs.Org.current()

    memory_map =
      %{
        "id" => feedback_memory_id(kind, title, content, scope_path),
        "kind" => kind,
        "status" => "proposed",
        "title" => title,
        "summary" => String.slice(content, 0, 200),
        "content" => content,
        "scope_path" => scope_path,
        "importance" => 3,
        "tags" => ["feedback", kind],
        "triggers" => [],
        "failure_modes" => [],
        "created_by" => %{
          "type" => "developer",
          "id" => Acs.Org.developer_name(),
          "org" => org
        },
        "org" => org
      }
      |> Acs.MCP.MemoryProvenance.enrich_memory_map(args)

    case Acs.Memory.validate(memory_map) do
      :ok ->
        memory = Acs.Memory.new(memory_map)

        actor_id = args["_auth_attribution"] || args["_auth_agent_id"] || Acs.Org.developer_name()

        with {:ok, _} <-
               Acs.Memory.Store.save(memory,
                 actor: %{type: "developer_key", id: actor_id},
                 source: "mcp",
                 message: "Create feedback memory #{memory.id}"
               ) do
          :ok
        else
          {:error, reason} ->
            Logger.warning(
              "[Tools] Feedback memory save failed for '#{title}': #{inspect(reason)}"
            )

            :ok
        end

      {:error, reasons} ->
        Logger.warning(
          "[Tools] Feedback memory validation failed for '#{title}': #{Enum.join(reasons, "; ")}"
        )

        :ok
    end
  end

  defp derive_scope_from_task(task_id) when is_binary(task_id) do
    case Acs.Acs.get_task(task_id) do
      %{file_paths: [first | _]} when is_binary(first) ->
        derive_scope_from_path(first)

      _ ->
        nil
    end
  end

  defp derive_scope_from_task(_), do: nil

  defp derive_scope_from_path(path) when is_binary(path) do
    path
    |> String.trim_leading("apps/")
    |> String.trim_leading("lib/")
    |> String.replace(~r{/[\w\-]+\.\w+$}, "")
    |> String.replace("/", ".")
  end

  defp maybe_put_option(opts, _key, nil), do: opts
  defp maybe_put_option(opts, key, value), do: Keyword.put(opts, key, value)
end
