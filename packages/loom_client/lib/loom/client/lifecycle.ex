# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Lifecycle do
  @moduledoc "Storage lifecycle and accounting history over the public service contract."
  for action <-
        ~w(status policy_get policy_set archive_prepare archive_prune archive_read archive_list retention_candidates import_open import_chunk import_preview import_activate history_correct history_list restore_status restore_begin restore_reconcile restore_open restore_preview restore_settle scope_status scope_retire scope_expire service_status service_configure archive_gc_preview archive_gc_prune retention_expire)a do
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
