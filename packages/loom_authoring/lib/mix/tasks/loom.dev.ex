# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Mix.Tasks.Loom.Dev do
  use Mix.Task
  @shortdoc "Author, test, deploy and inspect Loom workflows"
  def run(args) do
    Mix.Task.run("app.start")
    Logger.configure(level: :emergency)
    {status, result} = Loom.Dev.execute(args)
    encoded = Jason.encode!(result)

    if byte_size(encoded) > 262_144 do
      IO.puts(
        Jason.encode!(%{
          schema_version: 1,
          error: %{
            code: "response_limit_exceeded",
            message:
              "Use an exact step/attempt inspection. A command may already have been accepted."
          }
        })
      )

      exit({:shutdown, 1})
    end

    IO.puts(encoded)

    if status == :error or result[:valid] == false or result["valid"] == false,
      do: exit({:shutdown, 1})
  end
end
