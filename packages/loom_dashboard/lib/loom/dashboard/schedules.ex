# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Schedules do
  @moduledoc false
  use Phoenix.Component
  import Phoenix.LiveView, only: [start_async: 3, cancel_async: 2, push_patch: 2]
  alias Loom.Dashboard.{Access, Actions, Live}
  @writes [:create_schedule, :set_schedule, :trigger_schedule]
  @params ~w(workspace schedule schedule_after occurrence_after schedule_request)

  def empty do
    %{
      capabilities: [],
      catalog: nil,
      snapshot: nil,
      history: nil,
      after_sequence: 0,
      draft: nil,
      command: nil,
      action: nil,
      receipt: nil,
      confirmed: false,
      busy: false,
      uncertain: false,
      notice: nil,
      fields: %{}
    }
  end

  def capabilities(resolver, access) do
    with true <- function_exported?(resolver, :schedule_actions, 1),
         actions when is_list(actions) <- resolver.schedule_actions(access),
         true <- Enum.all?(actions, &(&1 in [:read | @writes])),
         true <- :read in actions do
      if function_exported?(resolver, :authorize_action, 3), do: Enum.uniq(actions), else: [:read]
    else
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  def templates(resolver, access) do
    with true <- function_exported?(resolver, :schedule_templates, 1),
         {:ok, items} when is_list(items) <- resolver.schedule_templates(access),
         true <- length(items) <= 20,
         true <- Enum.all?(items, &valid_template?/1),
         true <- length(Enum.uniq_by(items, & &1.id)) == length(items),
         {:ok, encoded} <- Jason.encode(items),
         true <- byte_size(encoded) <= 262_144 do
      {:ok, Enum.map(items, &Map.take(&1, [:id, :label, :definition, :input]))}
    else
      _ -> {:error, %{code: :forbidden}}
    end
  rescue
    _ -> {:error, %{code: :forbidden}}
  catch
    _, _ -> {:error, %{code: :forbidden}}
  end

  defp valid_template?(%{id: id, label: label, definition: definition, input: input}) do
    valid_text?(id, 256) and valid_text?(label, 160) and
      match?(
        {:ok, _},
        Loom.Schedule.validate(
          Loom.Schedule.create(definition, "validation", "validation", input,
            interval_ms: 60_000,
            start_at_unix_ms: 1,
            misfire: :coalesce,
            misfire_grace_ms: 0,
            reason: "Validate host template"
          )
        )
      )
  end

  defp valid_template?(_), do: false

  defp valid_text?(text, max) when is_binary(text),
    do: byte_size(text) in 1..max and String.valid?(text) and String.trim(text) != ""

  defp valid_text?(_, _), do: false

  def path(base, params),
    do:
      Live.path(
        String.trim_trailing(base, "/") <> "/schedules",
        Map.take(params, @params)
        |> Map.update("occurrence_after", "", fn value ->
          if value in [0, "0"], do: "00", else: value
        end)
      )

  def reset(socket) do
    socket =
      if socket.assigns.schedules.busy,
        do: cancel_async(socket, {:schedule, socket.assigns.schedules.command.command_id}),
        else: socket

    assign(socket, schedules: empty())
  end

  def params(socket, incoming) do
    state = socket.assigns.schedules

    own_request =
      state.command && incoming["schedule_request"] == state.command.command_id &&
        incoming["schedule"] == state.command.schedule_id

    changed =
      Enum.any?(~w(schedule schedule_request), fn key ->
        (socket.assigns.params[key] || "") != (incoming[key] || "")
      end)

    if socket.assigns.live_action != :schedules or (changed and !own_request),
      do: reset(socket),
      else: socket
  end

  # All polling and URL recovery is passive. Only an explicit confirmation dispatches.
  def load(socket, access) do
    caps = capabilities(socket.assigns.resolver, access)
    p = socket.assigns.params

    with true <- :read in caps,
         {:ok, catalog} <-
           Loom.schedules(access.instance, access.context,
             after_id: p["schedule_after"],
             limit: 20
           ),
         {:ok, snapshot, history, after_sequence} <- detail(access, p),
         {:ok, receipt} <- receipt(access, p) do
      socket =
        if socket.assigns.schedules.draft &&
             socket.assigns.schedules.draft.instance_id != catalog.instance_id,
           do: reset(socket),
           else: socket

      state = socket.assigns.schedules

      socket =
        if state.action && state.action not in caps && !state.confirmed,
          do: reset(socket),
          else: socket

      state = socket.assigns.schedules

      state = %{
        state
        | capabilities: caps,
          catalog: catalog,
          snapshot: snapshot,
          history: history,
          after_sequence: after_sequence,
          receipt: receipt
      }

      state =
        if receipt,
          do: %{state | confirmed: true, uncertain: false, draft: nil, notice: nil},
          else: state

      state =
        if p["schedule_request"] not in [nil, ""] && !receipt && !state.busy,
          do: %{
            state
            | notice:
                state.notice ||
                  "Receipt not available. Refresh to check again; opening this link never submits work."
          },
          else: state

      assign(socket,
        schedules: state,
        error: nil,
        run: nil,
        runs: [],
        pending_action: nil,
        action_notice: nil,
        selected: nil,
        evidence: nil,
        artifacts: nil,
        inspection: nil,
        approvals: nil,
        graph: nil,
        page_title: "Loom · Cron jobs"
      )
    else
      result ->
        code =
          case result do
            {:error, %{code: code}} -> code
            _ -> :forbidden
          end

        socket
        |> reset()
        |> assign(error: code, run: nil, runs: [], page_title: "Loom · Cron jobs")
    end
  end

  defp detail(_access, %{"schedule" => ""}), do: {:ok, nil, nil, 0}

  defp detail(access, p) do
    case Loom.schedule(access.instance, access.context, p["schedule"]) do
      {:ok, snapshot} ->
        after_sequence =
          if p["occurrence_after"] == "",
            do: max(snapshot.last_sequence - 20, 0),
            else: String.to_integer(p["occurrence_after"])

        with {:ok, history} <-
               Loom.schedule_history(access.instance, access.context, snapshot.schedule_id,
                 after_sequence: after_sequence,
                 limit: 20
               ),
             do: {:ok, snapshot, history, after_sequence}

      {:error, %{code: :not_found}} ->
        {:ok, nil, nil, 0}

      error ->
        error
    end
  end

  defp receipt(_access, %{"schedule_request" => ""}), do: {:ok, nil}

  defp receipt(access, p) do
    case Loom.schedule_result(access.instance, access.context, p["schedule_request"]) do
      {:ok, receipt} ->
        if receipt.schedule_id == p["schedule"],
          do: {:ok, receipt},
          else: {:error, %{code: :forbidden}}

      {:error, %{code: :not_found}} ->
        {:ok, nil}

      error ->
        error
    end
  end

  def event("schedule_new", _, socket) do
    with true <- idle?(socket),
         {:ok, access} <- current_access(socket),
         true <- :create_schedule in capabilities(socket.assigns.resolver, access),
         {:ok, catalog} <- Loom.schedules(access.instance, access.context, limit: 1),
         {:ok, [first | _] = items} <- templates(socket.assigns.resolver, access) do
      start =
        DateTime.utc_now()
        |> DateTime.add(60)
        |> DateTime.truncate(:second)
        |> DateTime.to_naive()
        |> NaiveDateTime.to_iso8601()

      state = %{
        socket.assigns.schedules
        | action: :create_schedule,
          draft: %{instance_id: catalog.instance_id, templates: items},
          notice: nil,
          fields: %{
            "template" => first.id,
            "interval" => "60",
            "cadence" => "interval",
            "cron" => "0 */2 * * *",
            "timezone" => "UTC",
            "start" => start,
            "misfire" => "coalesce",
            "overlap" => "allow",
            "grace" => "0",
            "reason" => ""
          }
      }

      assign(socket, schedules: state)
    else
      _ ->
        notice(
          socket,
          "No approved schedule template is available, or creation is no longer authorized."
        )
    end
  end

  def event("schedule_edit", %{"action" => choice, "revision" => revision}, socket)
      when choice in ["pause", "resume", "trigger"] do
    action = if choice == "trigger", do: :trigger_schedule, else: :set_schedule

    with true <- idle?(socket),
         {:ok, access} <- current_access(socket),
         true <- action in capabilities(socket.assigns.resolver, access),
         {:ok, snapshot} <-
           Loom.schedule(access.instance, access.context, socket.assigns.params["schedule"]),
         true <- to_string(snapshot.revision) == revision,
         true <- choice == "trigger" or snapshot.enabled == (choice == "pause") do
      assign(socket,
        schedules: %{
          socket.assigns.schedules
          | action: action,
            draft: Map.put(snapshot, :choice, choice),
            fields: %{"reason" => ""},
            notice: nil
        }
      )
    else
      _ ->
        notice(
          socket,
          "Schedule changed or access is unavailable. Refresh and review its current state."
        )
    end
  end

  def event("schedule_change", %{"schedule" => fields}, socket) when is_map(fields) do
    state = socket.assigns.schedules
    fields = clean_fields(fields)

    if state.draft && !state.command && valid_fields?(fields),
      do:
        assign(socket,
          schedules: %{state | fields: Map.take(fields, Map.keys(state.fields)), notice: nil}
        ),
      else: socket
  end

  def event("schedule_preview", %{"schedule" => fields}, socket) when is_map(fields) do
    state = socket.assigns.schedules
    fields = clean_fields(fields)

    with true <- is_map(state.draft) and is_nil(state.command) and valid_fields?(fields),
         reason when is_binary(reason) <- fields["reason"],
         true <- valid_text?(reason, 4096),
         preview_state = %{state | fields: fields},
         {:ok, command} <- build(preview_state, fields, String.trim(reason)),
         {:ok, access} <- current_access(socket),
         :ok <- authorize(socket.assigns.resolver, access, preview_state, command) do
      assign(socket, schedules: %{state | command: command, fields: fields, notice: nil})
    else
      _ ->
        notice(
          socket,
          "Review the template, UTC start and cadence: a numeric five-field cron expression with an IANA timezone or a whole-second interval (1–31536000). Grace must be shorter than one minute for cron or the interval. A reason is required. Access and the template must still be current."
        )
    end
  end

  def event("schedule_confirm", _, socket) do
    state = socket.assigns.schedules
    if state.command && !state.confirmed && !state.busy, do: dispatch(socket), else: socket
  end

  def event("schedule_retry", _, socket) do
    state = socket.assigns.schedules

    if state.uncertain && state.command && !state.receipt && !state.busy,
      do: dispatch(socket),
      else: socket
  end

  def event("schedule_clear", _, socket) do
    if socket.assigns.schedules.busy,
      do: socket,
      else:
        socket
        |> reset()
        |> push_patch(
          to:
            path(socket.assigns.base_path, Map.delete(socket.assigns.params, "schedule_request"))
        )
  end

  def event(_, _, socket), do: socket

  defp idle?(socket),
    do:
      !socket.assigns.schedules.busy && !socket.assigns.schedules.draft &&
        !socket.assigns.schedules.command &&
        socket.assigns.params["schedule_request"] in [nil, ""]

  # LiveView adds untouched-input metadata to browser form events.
  defp clean_fields(fields),
    do:
      Map.reject(fields, fn {key, _} -> is_binary(key) && String.starts_with?(key, "_unused_") end)

  defp valid_fields?(fields),
    do:
      map_size(fields) <= 10 &&
        Enum.all?(fields, fn {key, value} ->
          key in ~w(template interval cadence cron timezone start misfire overlap grace reason) and
            is_binary(value) and byte_size(value) <= 4096 and String.valid?(value)
        end)

  defp id(prefix), do: prefix <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  # A one-off run has no interval; a skip grace period may be up to one day.
  defp cadence(%{"cadence" => "once"}), do: {:ok, :once, 86_400}

  defp cadence(%{"cadence" => "cron", "cron" => expression}) do
    case Loom.Schedule.next_cron(expression, 0) do
      {:ok, _} -> {:ok, expression, 60}
      _ -> :error
    end
  end

  defp cadence(fields) do
    with true <- fields["cadence"] in [nil, "interval"],
         {seconds, ""} when seconds in 1..31_536_000 <- Integer.parse(fields["interval"] || "") do
      {:ok, nil, seconds}
    else
      _ -> :error
    end
  end

  defp build(%{action: :create_schedule, draft: draft}, fields, reason) do
    with template when is_map(template) <-
           Enum.find(draft.templates, &(&1.id == fields["template"])),
         {:ok, timing, seconds} <- cadence(fields),
         {:ok, start} <- NaiveDateTime.from_iso8601(normalize_start(fields["start"])),
         ms <- start |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond),
         {:ok, policy, grace} <- misfire(fields, seconds),
         {:ok, overlap} <- overlap(fields["overlap"]) do
      command =
        Loom.Schedule.create(
          template.definition,
          id("schedule-"),
          id("dashboard-schedule-"),
          template.input,
          interval_ms: seconds * 1000,
          timezone: if(is_binary(timing), do: Map.get(fields, "timezone", "UTC"), else: "UTC"),
          start_at_unix_ms: ms,
          misfire: policy,
          misfire_grace_ms: grace * 1000,
          overlap: overlap,
          reason: reason
        )

      command =
        case timing do
          nil ->
            command

          :once ->
            command |> Map.delete(:interval_ms) |> Map.merge(%{once: true, timezone: "UTC"})

          expression ->
            command |> Map.delete(:interval_ms) |> Map.put(:cron, expression)
        end

      with {:ok, _} <- Loom.Schedule.validate(command), do: {:ok, command}
    else
      _ -> :error
    end
  end

  defp build(%{action: :set_schedule, draft: draft}, _, reason),
    do:
      {:ok,
       Loom.Schedule.change(draft, id("dashboard-schedule-"), draft.choice == "resume", reason)}

  defp build(%{action: :trigger_schedule, draft: draft}, _, reason),
    do: {:ok, Loom.Schedule.trigger(draft, id("dashboard-schedule-"), reason)}

  defp normalize_start(value) when is_binary(value) and byte_size(value) == 16, do: value <> ":00"
  defp normalize_start(value) when is_binary(value), do: value
  defp normalize_start(_), do: ""
  defp overlap(nil), do: {:ok, :allow}

  defp overlap(value) do
    case Enum.find(~w(allow forbid buffer_one cancel_other)a, &(Atom.to_string(&1) == value)) do
      nil -> :error
      policy -> {:ok, policy}
    end
  end

  defp misfire(%{"misfire" => "coalesce"}, _), do: {:ok, :coalesce, 0}

  defp misfire(%{"misfire" => "skip", "grace" => grace}, interval) do
    case Integer.parse(grace) do
      {n, ""} when n >= 0 and n < interval -> {:ok, :skip, n}
      _ -> :error
    end
  end

  defp misfire(_, _), do: :error

  defp dispatch(socket) do
    state = socket.assigns.schedules

    with {:ok, access} <- current_access(socket),
         :ok <- authorize(socket.assigns.resolver, access, state, state.command) do
      resolver = socket.assigns.resolver
      session = socket.assigns.host_session
      workspace = socket.assigns.params["workspace"]
      binding = Actions.identity(access)

      params =
        socket.assigns.params
        |> Map.put("schedule", state.command.schedule_id)
        |> Map.put("schedule_request", state.command.command_id)
        |> Map.delete("occurrence_after")

      socket
      |> assign(schedules: %{state | busy: true, confirmed: true, uncertain: false, notice: nil})
      |> push_patch(to: path(socket.assigns.base_path, params))
      |> start_async({:schedule, state.command.command_id}, fn ->
        with {_, {:ok, fresh}} <- Access.load(resolver, session, workspace),
             true <- Actions.identity(fresh) == binding,
             :ok <- authorize(resolver, fresh, state, state.command) do
          apply(Loom, state.action, [fresh.instance, fresh.context, state.command])
        else
          _ -> {:error, %{code: :forbidden}}
        end
      end)
    else
      _ -> notice(socket, error(:forbidden))
    end
  end

  defp authorize(resolver, access, state, command) do
    with true <- state.action in capabilities(resolver, access),
         {:ok, %{instance_id: instance}} <-
           Loom.schedules(access.instance, access.context, limit: 1),
         true <- instance == state.draft.instance_id,
         :ok <- authorize_target(resolver, access, state, command),
         :ok <- resolver.authorize_action(state.action, access, command),
         do: :ok
  rescue
    _ -> {:error, %{code: :forbidden}}
  catch
    _, _ -> {:error, %{code: :forbidden}}
  end

  defp authorize_target(
         resolver,
         access,
         %{action: :create_schedule, draft: draft, fields: fields},
         command
       ) do
    with {:ok, items} <- templates(resolver, access),
         template when is_map(template) <-
           Enum.find(
             draft.templates,
             &(&1.id == fields["template"] and &1.definition == command.definition and
                 &1.input == command.input)
           ),
         true <- template in items,
         do: :ok
  end

  defp authorize_target(_, access, _, command) do
    with {:ok, _} <- Loom.schedule(access.instance, access.context, command.schedule_id), do: :ok
  end

  def finish(socket, id, outcome) do
    state = socket.assigns.schedules

    if state.command && state.command.command_id == id do
      {message, uncertain} =
        case outcome do
          {:ok, {:ok, _}} -> {nil, false}
          {:ok, {:error, %{code: code}}} -> {error(code), code == :unavailable}
          _ -> {error(:unavailable), true}
        end

      socket =
        assign(socket, schedules: %{state | busy: false, notice: message, uncertain: uncertain})

      case current_access(socket) do
        {:ok, access} -> load(socket, access)
        _ -> reset(socket)
      end
    else
      socket
    end
  end

  defp current_access(socket) do
    with {:ok, access} <- Access.resolve(socket),
         true <- not is_nil(socket.assigns.access),
         true <- Actions.identity(access) == Actions.identity(socket.assigns.access),
         do: {:ok, access}
  end

  defp notice(socket, message),
    do: assign(socket, schedules: %{socket.assigns.schedules | notice: message})

  defp error(:stale_revision),
    do: "Schedule changed after this preview. Close the request and review the current revision."

  defp error(:forbidden),
    do:
      "Schedule access or the approved template is no longer available. Close the request and review again."

  defp error(:unavailable),
    do:
      "The result is uncertain. Refresh to check its saved receipt, or explicitly retry this same request."

  defp error(_), do: "Schedule request was not accepted. Close it and review the current state."
end
