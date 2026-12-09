# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Access do
  import Phoenix.Component

  def on_mount({resolver, prefix}, _params, session, socket) do
    on_mount({resolver, prefix, nil}, %{}, session, socket)
  end

  def on_mount({resolver, prefix, components}, params, session, socket),
    do: on_mount({resolver, prefix, components, nil}, params, session, socket)

  def on_mount({resolver, prefix, components, codec}, _params, session, socket) do
    components = components || %{}

    {:cont,
     assign(socket,
       resolver: resolver,
       host_session: session,
       base_path: prefix,
       runs_actions: components[:runs_actions],
       workflow_actions: components[:workflow_actions],
       account: components[:account],
       codec: codec
     )}
  end

  @doc """
  Validate the dashboard's `codec:` option: `[endpoint: url, credentials: :include]`.
  The browser posts encrypted values to `<endpoint>/decode`, so the endpoint must
  be HTTPS (or loopback HTTP for development). `credentials: :include` sends the
  browser's cookies for that endpoint, for a codec behind your sign-in.
  """
  def codec!(nil), do: nil

  def codec!(options) when is_list(options) do
    endpoint = Keyword.fetch!(options, :endpoint)
    uri = URI.parse(endpoint)

    loopback = uri.host in ["localhost", "127.0.0.1", "[::1]", "::1"]

    unless uri.scheme == "https" or (uri.scheme == "http" and loopback),
      do: raise(ArgumentError, "the dashboard codec endpoint must be https (or loopback http)")

    credentials = Keyword.get(options, :credentials, :omit)
    true = credentials in [:omit, :include]
    %{endpoint: String.trim_trailing(endpoint, "/"), credentials: Atom.to_string(credentials)}
  end

  def resolve(socket), do: elem(load(socket), 1)

  def load(socket) do
    load(socket.assigns.resolver, socket.assigns.host_session, socket.assigns.params["workspace"])
  end

  # The selector is only an opaque host catalog key. It never becomes an atom,
  # instance name or native scope supplied by the browser.
  def load(resolver, session, target) do
    case catalog(resolver, session) do
      {:ok, nil} ->
        {nil,
         if(is_nil(target), do: checked(fn -> resolver.resolve(session) end), else: denied())}

      {:ok, navigation} ->
        selected = if is_nil(target), do: navigation.default, else: target
        navigation = Map.put(navigation, :selected, selected)

        result =
          if Enum.any?(navigation.targets, &(&1.id == selected)) do
            checked(fn -> resolver.resolve_target(session, selected) end)
          else
            denied()
          end

        {navigation, result}

      _ ->
        {nil, denied()}
    end
  end

  # A session that has ended, when the host names its sign-in page.
  defp ended({:sign_in, "/" <> rest = path}) do
    if String.starts_with?(rest, ["/", "\\"]),
      do: denied(),
      else: {:error, %{code: :forbidden, sign_in: path}}
  end

  defp ended(_), do: denied()

  defp catalog(resolver, session) do
    Code.ensure_loaded!(resolver)

    callbacks =
      {function_exported?(resolver, :navigation, 1),
       function_exported?(resolver, :resolve_target, 2)}

    case callbacks do
      {false, false} ->
        {:ok, nil}

      {true, true} ->
        with {:ok, %{default: default, targets: targets}} <- resolver.navigation(session),
             true <- is_list(targets) and length(targets) in 1..50,
             true <- Enum.all?(targets, &valid_target?/1),
             ids <- Enum.map(targets, & &1.id),
             true <- length(Enum.uniq(ids)) == length(ids) and default in ids do
          {:ok, %{default: default, targets: Enum.map(targets, &Map.take(&1, [:id, :label]))}}
        else
          _ -> denied()
        end

      _ ->
        denied()
    end
  rescue
    _ -> denied()
  catch
    _, _ -> denied()
  end

  defp valid_target?(%{id: id, label: label}) when is_binary(id) and is_binary(label) do
    byte_size(id) in 1..64 and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, id) and
      byte_size(label) in 1..160 and String.valid?(label) and String.trim(label) != ""
  end

  defp valid_target?(_), do: false

  defp checked(callback) do
    case callback.() do
      {:ok, %{instance: _, context: context, title: title} = access}
      when is_map(context) and is_binary(title) ->
        {:ok, access}

      {:error, reason} ->
        ended(reason)

      _ ->
        denied()
    end
  rescue
    _ -> denied()
  catch
    _, _ -> denied()
  end

  defp denied, do: {:error, %{code: :forbidden}}
end
