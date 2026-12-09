# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Worker do
  @moduledoc """
  Engine-independent worker protocol. Uses a separate worker credential.

  Calls accept JSON-keyed maps. `discover` takes operations and optional after_id/limit;
  `pending` needs workflow_id and, like `discover` and `claim`, takes the worker's
  labels, worker_instance and build_id: it lists only attempts the worker may claim.
  Other calls need workflow_id, attempt_id and claim_id. `heartbeat` adds a positive sequence;
  a multi-scope worker credential adds the candidate's `scope` to every call for that attempt.
  `complete` adds outcome, output, receipt_ref, optional usage_microunits and optional
  boolean retryable and retry_after_ms; `false` keeps a `failed` outcome from an
  automatic step retry, and retry_after_ms sets its minimum delay.

  Persist the claim and effect receipt in the worker host. Start effects only
  after `start` succeeds and before the returned lease expires. Renew while
  working; stop beginning effects on renewal failure or cancel_requested. Retry
  transport failures with the SAME claim/sequence/result. Calls never retry an
  effect. A completion originally lacking usage may later add only its first
  usage_microunits value under the same claim, outcome, output and receipt. Both
  exact versions remain replayable; changing an existing usage value is rejected.
  Reconcile after a late receipt to settle accounting; never infer zero usage.
  Completion acknowledgment means evidence is durable, not that a
  suspended workflow resumed. Use application reconciliation for that.
  """
  for action <- [
        :runtime_prepare,
        :runtime_bound,
        :runtime_stopped,
        :runtime_status,
        :reserve_usage,
        :capture_usage,
        :usage_status,
        :presence,
        :discover,
        :pending,
        :claim,
        :start,
        :heartbeat,
        :complete,
        :status,
        :journal_begin,
        :journal_commit,
        :queries,
        :query_answer,
        :stream_emit,
        :metadata
      ] do
    def unquote(action)(client, command),
      do:
        Loom.Client.Transport.request(
          client,
          :post,
          "/v1/worker/" <> unquote(to_string(action)),
          command
        )
  end

  @doc "Scoped fleet observations, using an application/operator credential."
  def inventory(client), do: Loom.Client.Transport.request(client, :get, "/v1/workers", nil)
end
