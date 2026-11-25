defmodule Loom.Client.Dev do
  @moduledoc """
  Virtual time on a local development server (`mix loom.serve`); other servers
  answer 404.
  """
  def time(client), do: Loom.Client.Transport.request(client, :get, "/v1/dev/time", nil)

  @doc "Move the virtual clock forward by `ms`; every timer that becomes due fires."
  def advance_time(client, ms),
    do: Loom.Client.Transport.request(client, :post, "/v1/dev/time/advance", %{"ms" => ms})

  @doc "Jump the virtual clock to the next armed timer."
  def skip_time(client),
    do: Loom.Client.Transport.request(client, :post, "/v1/dev/time/skip", %{})
end
