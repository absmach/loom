defmodule Loom.Notifier do
  @moduledoc """
  Host adapter for durable workflow notifications.

  For Slack, PagerDuty, signed webhooks or email with routing, use the built-in
  `Loom.Alerts` adapter. Otherwise configure an instance with
  `notification: %{types: [...], adapter: MyApp.Notifier, adapter_options: %{}}`.
  Types are `:run_failed`, `:run_suspended`, `:run_completed`, `:run_cancelled`,
  `:run_rejected`, `:approval_needed` and `:budget_blocked`. Each notification is
  recorded in the same commit as the workflow transition that caused it, then
  delivered at least once by the instance's delivery owner.

  `notify/2` receives a package with `notification_id`, `type`, `instance_id`,
  `scope`, `workflow_id`, `host_run_id`, `name`, `definition_version`,
  `workflow_status`, `workflow_revision`, `step_id` (the waiting gate, or for a
  failed or suspended run the step that failed or is uncertain), `tags`, `actor_id`,
  `at_unix_ms` and the delivery `attempt` number. It carries no inputs, outputs or receipts; read
  them through authorized queries if needed. Deduplicate on `notification_id`.

  Return `:ok`, `{:ok, %{receipt_ref: ref}}`, or `{:error, reason}` to retry with
  exponential backoff (`retry_delay_ms`, default 1,000, capped at 5 minutes) up to
  `max_attempts` (default 8, at most 32), after which the record is kept as failed.
  Each call is bounded by `timeout_ms` (default 5,000) and runs in its own process.
  The owner polls every `poll_ms` (default 1,000) and is woken after each commit.
  """

  @callback notify(package :: map(), options :: map()) ::
              :ok | {:ok, map()} | {:error, term()}

  @doc "Host-only delivery counters for this instance owner since it started."
  def status(instance) do
    :loom_notification_service.status(:loom_instance.options(instance).notification_server)
  end

  @doc "Run one delivery pass now and return how many records were attempted. Intended for tests."
  def deliver_due(instance) do
    :loom_notification_service.deliver_due(:loom_instance.options(instance).notification_server)
  end
end
