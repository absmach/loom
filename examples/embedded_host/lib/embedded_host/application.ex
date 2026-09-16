defmodule EmbeddedHost.Application do
  use Application

  @impl true
  def start(_type, _args) do
    entry = %{module: EmbeddedHost.Operation, options: %{}, effect: :read_only}

    common = [
      storage: Application.fetch_env!(:embedded_host, :storage),
      authorization: %{module: EmbeddedHost.Policy, options: %{}},
      operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
    ]

    Supervisor.start_link(
      [
        {Loom, Keyword.merge(common, id: "example-a", name: EmbeddedHost.A)},
        {Loom, Keyword.merge(common, id: "example-b", name: EmbeddedHost.B)}
      ], strategy: :one_for_one, name: EmbeddedHost.Supervisor)
  end
end
