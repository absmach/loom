# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Dashboard.Pages do
  @moduledoc false
  use Phoenix.Component
  alias LoomService.Dashboard.Access

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <link rel="icon" type="image/svg+xml" href="/loom-assets/v1/favicon.svg" />
        <title>{assigns[:page_title] || "Loom"}</title>
        <link rel="stylesheet" href="/loom-assets/v1/dashboard.css" />
        <link rel="stylesheet" href="/assets/service.css" />
        <script defer src="/assets/phoenix.min.js">
        </script>
        <script defer src="/assets/phoenix_live_view.min.js">
        </script>
        <script type="module" src="/assets/app.js">
        </script>
      </head>
      <body>
        {@inner_content}
      </body>
    </html>
    """
  end

  slot(:inner_block, required: true)

  defp sheet(assigns) do
    ~H"""
    <div class="loom-dashboard loom-service-page" data-theme="dark" data-service-page>
      <main class="loom-panel loom-service-sheet">
        {render_slot(@inner_block)}
      </main>
    </div>
    """
  end

  def sign_in(assigns) do
    ~H"""
    <.sheet>
      <h1>Sign in to {@title}</h1>
      <p :if={@error} class="loom-callout" role="alert">{@error}</p>
      <.form for={%{}} action="/sign-in" method="post" class="loom-service-form">
        <input :if={@to != "/"} type="hidden" name="to" value={@to} />
        <label for="token">Your token</label>
        <input
          id="token"
          type="password"
          name="token"
          autocomplete="current-password"
          required
          autofocus
        />
        <button class="loom-button loom-button-primary" type="submit">Sign in</button>
      </.form>
      <p class="loom-muted">
        Whoever runs this server gives you one: it is on your line in the server's users file.
      </p>
    </.sheet>
    """
  end

  def forbidden(assigns) do
    ~H"""
    <.sheet>
      <h1>You can look, not start runs</h1>
      <p class="loom-muted">Your role is viewer. An operator can change it in the users file.</p>
      <a class="loom-button" href="/loom/overview">Back to the dashboard</a>
    </.sheet>
    """
  end

  def start(assigns) do
    ~H"""
    <.sheet>
      <h1>Start a run</h1>
      <p :if={@error} id="start-error" class="loom-callout" role="alert">{@error}</p>
      <p :if={@keys == []} class="loom-muted">No workflow is deployed yet.</p>
      <form :if={@keys != [] && !@selected} method="get" class="loom-service-form">
        <p class="loom-muted">Choose a workflow:</p>
        <ul class="loom-service-list">
          <li :for={{name, version} <- @keys}>
            <a href={path(name, version)}>{name} <small>version {version}</small></a>
          </li>
        </ul>
      </form>
      <.form
        :if={@selected}
        for={%{}}
        id="start-form"
        action="/start"
        method="post"
        class="loom-service-form"
      >
        <input type="hidden" name="command_id" value={@command_id} />
        <input type="hidden" name="workflow" value={elem(@selected, 0)} />
        <input type="hidden" name="version" value={elem(@selected, 1)} />
        <h2>{elem(@selected, 0)} <small>version {elem(@selected, 1)}</small></h2>
        <p :if={@definition[:description]}>{@definition.description}</p>
        <label for="input">Input, as a JSON object</label>
        <textarea id="input" name="input" rows="10" spellcheck="false" phx-no-format>{@input}</textarea>
        <details :if={@definition[:input_schema]}>
          <summary>What it accepts</summary>
          <pre>{Jason.encode!(json(@definition.input_schema), pretty: true)}</pre>
        </details>
        <div class="loom-service-buttons">
          <button class="loom-button loom-button-primary" type="submit">Start</button>
          <a class="loom-button" href="/start">Another workflow</a>
        </div>
      </.form>
      <p><a href="/loom">Back to runs</a></p>
    </.sheet>
    """
  end

  defp path(name, version),
    do: "/start?" <> URI.encode_query(workflow: name, version: version)

  # In the dashboard's top bar, on the Runs page and on a workflow's card.

  def account(assigns) do
    ~H"""
    <.form for={%{}} action="/sign-out" method="post" class="loom-service-account">
      <span title={"Signed in as #{@access.user.name}, #{@access.user.role}"}>{@access.user.name}</span>
      <button class="loom-button" type="submit">Sign out</button>
    </.form>
    """
  end

  def start_button(assigns) do
    ~H"""
    <a
      :if={@access && Access.may?(@access.user, :submit)}
      id="start-run"
      class="loom-button loom-button-primary"
      href="/start"
    >Start a run</a>
    """
  end

  def start_link(assigns) do
    ~H"""
    <a
      :if={Access.may?(@access.user, :submit)}
      href={path(@workflow.name, @workflow.definition_version)}
    >Start a run →</a>
    """
  end

  @doc "A first input for the form, from the workflow's schema."
  def example_input(%{input_schema: schema}) do
    case example(json(schema)) do
      value when is_map(value) -> Jason.encode!(value, pretty: true)
      _ -> "{}"
    end
  end

  def example_input(_), do: "{}"

  defp example(%{"default" => value}), do: value
  defp example(%{"const" => value}), do: value
  defp example(%{"enum" => [value | _]}), do: value
  defp example(%{"type" => [type | _]} = schema), do: example(%{schema | "type" => type})

  defp example(%{"properties" => properties} = schema) when is_map(properties) do
    required = schema["required"] || []

    # What is required; all of it when nothing is.
    for {name, property} <- properties, required == [] or name in required, into: %{} do
      {name, example(property)}
    end
  end

  defp example(%{"type" => "object"}), do: %{}
  defp example(%{"type" => "array"}), do: []
  defp example(%{"type" => "string"}), do: ""
  defp example(%{"type" => type} = s) when type in ["integer", "number"], do: s["minimum"] || 0
  defp example(%{"type" => "boolean"}), do: false
  defp example(_), do: nil

  # Stored JSON has :null for null.
  defp json(:null), do: nil
  defp json(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), json(v)} end)
  defp json(list) when is_list(list), do: Enum.map(list, &json/1)
  defp json(value), do: value

  @doc "Why a run was not started."
  def problem(%{code: :not_json, position: at}),
    do: "The input is not valid JSON, at character #{at + 1}."

  def problem(%{code: :not_an_object}),
    do: "The input must be a JSON object, like {\"topic\": \"otters\"}."

  def problem(%{code: :unknown_workflow}),
    do: "This version is no longer deployed. Choose another one."

  def problem(%{code: :invalid_input, path: path, reason: reason}) do
    where = path |> Enum.reject(&(&1 in [:input, "input"])) |> Enum.map_join(".", &to_string/1)

    "The input is not what the workflow accepts" <>
      if(where == "", do: "", else: ", at #{where}") <> ": #{words(reason)}."
  end

  def problem(%{code: :unavailable}),
    do: "The server did not answer. Start it again: it will not run twice."

  def problem(%{code: code}), do: "The run was not started: #{words(code)}."

  defp words(value) when is_atom(value) or is_binary(value),
    do: value |> to_string() |> String.replace("_", " ")

  defp words(value), do: inspect(value)
end
