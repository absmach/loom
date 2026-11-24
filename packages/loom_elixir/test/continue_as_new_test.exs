defmodule LoomContinueAsNewTest do
  # A long agent or session continues as a new run of the same definition, with
  # fresh journal and deadline, instead of reaching the journal's limits.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Each run handles one turn; turns 1 and 2 continue, turn 3 finishes.
  defmodule Session do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      turn = envelope.input["workflow"]["turn"]

      {:ok, _} =
        Loom.Journal.step(options, "reply/#{turn}", :read_only, fn -> {:ok, %{"turn" => turn}} end)

      if turn < 3 do
        Loom.Journal.continue_as_new(options, %{
          "turn" => turn + 1,
          "history" => "summary #{turn}"
        })
      else
        Loom.Operation.result(envelope, :completed, %{"final" => turn})
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "sessions"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"chat.session", "1"} => %{
             module: Session,
             options: %{},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  test "a run continues as new runs of the same definition until it finishes", %{i: i} do
    definition =
      Loom.Workflow.new("session",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 1,
          max_attempts: 2,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("turn", "chat.session", "1")

    {:ok, %{workflow_id: first}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, "s1", "s1", %{"turn" => 1}))

    chain =
      Enum.reduce(1..3, [first], fn _, [current | _] = acc ->
        {:ok, done} = Loom.Testing.await_status(i, @context, current, :completed, timeout: 10_000)

        case hd(done.steps).output do
          %{"continued_as" => next} -> [next | acc]
          %{"final" => 3} -> acc
        end
      end)
      |> Enum.reverse()

    assert length(chain) == 3
    [_, second, third] = chain

    {:ok, s} = Loom.get(i, @context, second)
    assert s.continued_from == first
    {:ok, t} = Loom.get(i, @context, third)
    assert t.continued_from == second
    assert hd(t.steps).output == %{"final" => 3}
    {:ok, f} = Loom.get(i, @context, first)
    assert f.continued_from == :null
  end
end
