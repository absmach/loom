defmodule Loom.Code.Config do
  @moduledoc "Trusted, host-owned configuration; paths and commands never come from workflow input."
  def new!(options) do
    options = Map.new(options)
    repositories = Map.fetch!(options, :repositories)
    true = is_map(repositories) and map_size(repositories) > 0

    repositories =
      Map.new(repositories, fn {id, repository} ->
        true = is_binary(id) and byte_size(id) > 0
        repository = Map.new(repository)
        path = Path.expand(Map.fetch!(repository, :path))
        base_ref = Map.get(repository, :base_ref, "HEAD")
        true = is_binary(base_ref) and not String.starts_with?(base_ref, "-")
        checks = Map.fetch!(repository, :checks)
        true = is_list(checks) and length(checks) in 1..4

        Enum.each(checks, fn {program, args} ->
          true = is_binary(program) and is_list(args) and Enum.all?(args, &is_binary/1)
        end)

        {id, %{path: path, base_ref: base_ref, checks: checks}}
      end)

    %{module: agent, options: agent_options} = Map.fetch!(options, :agent)
    true = is_atom(agent) and is_map(agent_options)
    key = Map.get_lazy(options, :receipt_key, fn -> :crypto.strong_rand_bytes(32) end)
    true = is_binary(key) and byte_size(key) >= 32
    timeout = Map.get(options, :timeout_ms, 300_000)
    true = is_integer(timeout) and timeout > 0 and timeout <= 2_147_483_647

    %{
      repositories: repositories,
      workspace_root: Path.expand(Map.fetch!(options, :workspace_root)),
      agent: %{module: agent, options: agent_options},
      receipt_key: key,
      timeout_ms: timeout,
      max_output_bytes: 65_536
    }
  end
end
