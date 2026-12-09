# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Service do
  @moduledoc "Host health probe. Admission settings use the authorized Loom.Lifecycle contract."
  def ready?(instance), do: :loom_service_control.ready(instance)
end
