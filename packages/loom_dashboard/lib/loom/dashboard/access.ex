defmodule Loom.Dashboard.Access do
  import Phoenix.Component

  def on_mount({resolver, prefix}, _params, session, socket) do
    {:cont, assign(socket, resolver: resolver, host_session: session, base_path: prefix)}
  end

  def resolve(socket) do
    case socket.assigns.resolver.resolve(socket.assigns.host_session) do
      {:ok, %{instance: _, context: _, title: title} = access} when is_binary(title) ->
        {:ok, access}

      _ ->
        {:error, %{code: :forbidden}}
    end
  rescue
    _ -> {:error, %{code: :forbidden}}
  catch
    _, _ -> {:error, %{code: :forbidden}}
  end
end
