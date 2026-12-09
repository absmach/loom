# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = Enum.map(Application.get_env(:loom_code, :instances, []), &Loom.Code.child_spec/1)
    Supervisor.start_link(children, strategy: :one_for_one, name: Loom.Code.Supervisor)
  end
end
