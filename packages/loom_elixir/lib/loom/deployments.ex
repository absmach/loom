# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Deployments do
  @moduledoc """
  Workflow versions and operations deployed to a running instance, kept in its
  store. `Loom.Server` serves them next to the host's own.

  A deployment is data: definitions, and how their operations run. An operation is
  one that remote workers run (`dispatch: :remote`) or a destination of `Loom.HTTP`;
  code stays with the host, whose `operations` a deployment cannot replace.

  - **A version never changes.** Other content under the same name and version is
    refused, also after the version was retired. Deploying the same content again
    changes nothing, so a deployment can be repeated safely.
  - **All or nothing.** A refused deployment changes nothing, and its error lists
    every problem.
  - **A source holds what it deploys**, for example `"folder"` or `"api"`. With
    `replace: true` the deployment is everything the source holds: it lets go of its
    other versions. A version no source holds is retired.
  - **A retired version starts no new runs from the server.** Its runs go on, and
    failed ones can still be retried: its operations stay. Schedules and event
    triggers keep the definition they were created with, until they are changed.
  - **What a run relies on of an operation never changes**: its effect, recovery,
    retries and whether its calls are recorded. A later deployment may change its
    lease, or the address and headers of an HTTP destination.

  An instance holds up to 1,000 active versions and 1,000 operations. The policy is
  asked for `:manage_deployments` and `:observe_deployments`.
  """

  @doc """
  Deploy `workflows` (a list of definitions) for `source`. Options:

  - `:operations`: registrations to set, by `{name, version}`
  - `:default`: the registration of an operation the definitions name that is not
    known yet. Without it, such a definition is refused.
  - `:replace`: this is everything the source holds
  - `:dry_run`: only report what would happen
  - `:overwrite`: let versions change. For development; runs of a changed version
    may no longer resume.

  Returns what was `deployed`, `unchanged` and `retired`, the `operations` that were
  added or changed, and the `revision`; or `{:error, %{code: :deployment_refused,
  problems: problems}}`.
  """
  def deploy(instance, context, source, workflows, options \\ []) do
    options = Keyword.validate!(options, [:operations, :default, :replace, :dry_run, :overwrite])

    command =
      Map.merge(
        %{schema_version: 1, source: source, workflows: workflows, operations: %{}},
        Map.new(options)
      )

    :loom_deployment.deploy(instance, context, command)
  end

  @doc """
  Let `source` go of versions (`{name, version}`). `:operations` also removes deployed
  operations, which no active version may name: a run that still needs one stops
  there until it is deployed again. `:dry_run` only reports.
  """
  def retire(instance, context, source, workflows, options \\ []) do
    options = Keyword.validate!(options, [:operations, :dry_run])

    command =
      Map.merge(
        %{schema_version: 1, source: source, workflows: workflows, operations: []},
        Map.new(options)
      )

    :loom_deployment.retire(instance, context, command)
  end

  @doc "The active versions, those retired last, and the deployed operations."
  def list(instance, context), do: :loom_deployment.list(instance, context)

  @doc "One version with its definition, also when it was retired."
  def get(instance, context, name, version),
    do: :loom_deployment.get(instance, context, name, version)

  @doc "For the host itself: the definition of an active version, as `{:ok, definition}` or `:error`."
  def fetch(instance, {name, version}), do: :loom_deployment.workflow(instance, name, version)

  @doc "For the host itself: the active versions, as a map from `{name, version}` to digest."
  def active(instance), do: :loom_deployment.workflows(instance)

  @doc "Every operation a definition names, also in undo, loops, failure handlers and nested definitions."
  def operations(definition), do: :loom_deployment.operations(definition)
end
