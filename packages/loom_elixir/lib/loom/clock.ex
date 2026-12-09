# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Clock do
  @moduledoc """
  Virtual time for development and tests.

  Loom reads time and arms every sleep, wait timeout, retry backoff, flow release,
  step timeout and run deadline through one engine clock. Production uses real
  time. A development or test VM can switch the node to virtual time with
  `virtual/0`: the clock keeps running at real speed, and `advance/1` moves it
  forward, delivering every timer that becomes due at once. A run that sleeps for
  a day then finishes in milliseconds, with the same journal, leases and
  deadlines it would have in production.

  Virtual time is node-wide, only moves forward, and needs in-memory storage
  (`storage: :ets`): PostgreSQL keeps its own clock. Never enable it on a node
  that serves real work. `Loom.Server.Dev` (`mix loom.serve`) enables it and can
  skip time automatically.
  """

  @doc "Switch this node to virtual time (idempotent)."
  def virtual, do: :loom_clock.virtual()

  @doc """
  Move virtual time forward by `ms` (at most one year) and deliver what is due.
  Returns `{:ok, now_unix_ms}`, or `{:error, :real_clock}` on real time.
  """
  def advance(ms), do: :loom_clock.advance(ms)

  @doc """
  Jump to the next armed timer and deliver it. Returns `{:ok, now_unix_ms}`,
  `{:ok, :none}` when no timer is armed, or `{:error, :real_clock}`.
  """
  def skip, do: :loom_clock.skip()

  @doc """
  Whether run `workflow_id` of `instance` waits on time alone (a sleep, a retry
  backoff or a rate limit refill), with no attempt queued or running: time can
  be skipped for it without timing out a wait for a signal, answer or approval.
  """
  def waits_on_time?(instance, workflow_id),
    do: :loom_clock_skipper.waits_on_time(instance, workflow_id)

  @doc "The clock: `mode` (`:real` or `:virtual`), `now_unix_ms`, `offset_ms`, `next_timer_unix_ms` and `timers`."
  def status, do: :loom_clock.status()

  @doc """
  A child spec that skips time automatically for `instance`: when every active run
  waits on time alone (a sleep or a retry backoff) and nothing is queued, running
  or ready, for two checks in a row, the clock jumps to the next timer. A run that
  waits for a signal, event, approval or child run pauses skipping, so its wait is
  never timed out unseen; advance by hand to test a timeout.
  """
  def auto_skip(instance),
    do: %{id: {__MODULE__, :auto_skip}, start: {:loom_clock_skipper, :start_link, [instance]}}
end
