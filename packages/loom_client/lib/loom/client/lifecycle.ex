defmodule Loom.Client.Lifecycle do
  @moduledoc "Storage lifecycle and accounting history over the public service contract."
  for action <-
        ~w(status policy_get policy_set archive_prepare archive_prune archive_read archive_list retention_candidates import_open import_chunk import_preview import_activate history_correct history_list restore_status restore_begin restore_reconcile restore_open)a do
    def unquote(action)(client, command),
      do:
        Loom.Client.Transport.request(
          client,
          :post,
          "/v1/lifecycle/" <> unquote(to_string(action)),
          command
        )
  end
end
