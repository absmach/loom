defmodule Loom.Lifecycle do
  @moduledoc "Scoped archive, retention, historical accounting and controlled recovery contracts."
  for action <-
        ~w(status policy_get policy_set archive_prepare archive_prune archive_read archive_list retention_candidates import_open import_chunk import_preview import_activate history_correct history_list restore_status restore_begin restore_reconcile restore_open)a do
    def unquote(action)(instance, context, command),
      do: :loom_lifecycle.request(instance, unquote(action), context, command)
  end
end
