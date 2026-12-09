# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Dashboard.Errors do
  @moduledoc false
  def render(template, _), do: Phoenix.Controller.status_message_from_template(template)
end
