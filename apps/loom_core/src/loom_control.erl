%% Native Control API. Host-built context and commands are separate arguments.
-module(loom_control).
-export([pause/3, unpause/3, resolve_step/3, reschedule_timer/3, set_breakpoints/3, answer/3, signal/3, replay/3, rewind/3, rewind_with/4, recover_build/3, bulk_select/3]).
-export([cancel_child/4, deliver/5]).
%% Exported for tests: a cancel of a held run read before a change.
-export([cancel_held/3]).
-include_lib("loom_store/include/loom_store.hrl").
-export([report_attempt/3]).
-export([create_schedule/3, set_schedule/3, trigger_schedule/3, backfill_schedule/3, submit_scheduled/4]).
-export([set_budget/3, set_outstanding_capacity/3, set_capacity/3, bulk_retry/3, bulk_cancel/3, submit/3, decide_gate/3, cancel/3, reconcile/3, cancel_effect/3, resume/3, retry/3, schedule_retry/3, cancel_retry/3, correct_usage/3]).

report_attempt_call(Instance, Context, Command) -> loom_attempt_reports:submit(Instance, Context, Command).

cancel_child(Registry, O, C, Cmd) ->
    loom_api:command(fun() ->
        case loom_workflow:boundary(cancel, C, Cmd) of
            ok ->
                Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
                case loom_workflow:lookup(O, C, maps:get(workflow_id, Cmd)) of
                    {ok, P} -> case loom_project_sup_sup:project_pid(Manager, P#project.id) of
                        {ok, Sup} ->
                            {loom_project_coordinator, Pid, _, _} = lists:keyfind(loom_project_coordinator, 1,
                                supervisor:which_children(Sup)),
                            gen_server:call(Pid, {workflow_command, cancel, C, Cmd}, 10000);
                        %% A child held by flow control has no coordinator yet.
                        _ when P#project.status =:= held ->
                            case loom_workflow:prepare_command(cancel, P, C, Cmd, O) of
                                {ok, Reply, Prepared, cancel_held} ->
                                    Audit = #{<<"actor_id">> => maps:get(id, maps:get(actor, C)),
                                        <<"command_id">> => maps:get(command_id, Cmd), <<"reason">> => maps:get(reason, Cmd)},
                                    case cancel_held(Prepared, O, Audit) of
                                        {ok, _} -> {ok, Reply};
                                        Error -> Error
                                    end;
                                {ok, Reply, _, replay} -> {ok, Reply};
                                Other -> Other
                            end;
                        _ -> loom_workflow:error_result(unavailable)
                    end;
                    Error -> Error
                end;
            Error -> Error
        end
    end).

create_schedule_call(Instance, Context, Command) -> loom_schedule:call(create_schedule, Instance, Context, Command).
set_schedule_call(Instance, Context, Command) -> loom_schedule:call(set_schedule, Instance, Context, Command).
trigger_schedule_call(Instance, Context, Command) -> loom_schedule:call(trigger_schedule, Instance, Context, Command).

%% Internal serialized recovery-owner path: never calls its parent or itself.
%% Occurrence identity is durable before this runs; normal workflow admission,
%% current submit authority and operation registry validation remain mandatory.
submit_scheduled(Registry, Options, Context, Command) ->
    case loom_workflow:boundary(submission, Context, Command) of
        ok -> case validate_submission(Command, Options) of
            {ok, _} -> case authorize_unpaused(Options, Context, Command) of
                Decision when Decision =:= ok; Decision =:= hold ->
                    start_with(Options, Context, Command, held(Decision, Options, Context, Command,
                        loom_flow:wrap(Options, Context, Command, fun(Project) ->
                            Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
                            loom_project_sup_sup:start_project(Manager, Project, loom_workflow:tasks(Project), Options)
                        end)));
                Error -> replayed(Options, Context, Command, Error)
            end;
            Error -> Error
        end;
        Error -> Error
    end.

set_budget_call(Instance, Context, Command) -> loom_capacity_control:call(set_budget, Instance, Context, Command).

set_outstanding_capacity_call(Instance, Context, Command) -> loom_capacity_control:call(set_outstanding_capacity, Instance, Context, Command).

set_capacity_call(Instance, Context, Command) -> loom_capacity_control:call(set_capacity, Instance, Context, Command).

bulk_retry_call(Instance, Context, Command) -> loom_bulk:retry(Instance, Context, Command).

bulk_cancel_call(Instance, Context, Command) -> loom_bulk:cancel(Instance, Context, Command).

correct_usage_call(Instance, Context, Command) ->
    case loom_workflow:boundary(correct_usage, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance),
            loom_telemetry:span(Options, correct_usage, fun() -> loom_usage_correction:command(Options, Context, Command) end);
        Error -> Error
    end.

retry_call(Instance, Context, Command) -> continuation(retry, Instance, Context, Command).
resume_call(Instance, Context, Command) -> continuation(resume, Instance, Context, Command).
schedule_retry_call(Instance, Context, Command) -> continuation(schedule_retry, Instance, Context, Command).
cancel_retry_call(Instance, Context, Command) -> continuation(cancel_retry, Instance, Context, Command).
continuation(Action, Instance, Context, Command) ->
    case loom_workflow:boundary(Action, Context, Command) of
        ok -> loom_telemetry:span(loom_instance:options(Instance), Action, fun() ->
            gen_server:call(loom_instance:service(Instance, loom_instance_recovery), {Action, Context, Command}, 30000) end);
        Error -> Error
    end.

reconcile_call(Instance, Context, Command) -> recover(reconcile, Instance, Context, Command).
cancel_effect_call(Instance, Context, Command) -> recover(cancel_effect, Instance, Context, Command).

recover(Action, Instance, Context, Command) ->
    case loom_workflow:boundary(Action, Context, Command) of
        ok -> loom_telemetry:span(loom_instance:options(Instance), Action, fun() ->
            gen_server:call(loom_instance:service(Instance, loom_reconciler), {Action, Context, Command}, 10000) end);
        Error -> Error
    end.

submit_call(Instance, Context, Command) ->
    case loom_workflow:boundary(submission, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance),
            loom_telemetry:span(Options, submission, fun() ->
                case maps:get(profile, Options, embedded) of
                    embedded -> admit(Instance, Options, Context, Command);
                    _ -> loom_workflow:error_result(unsupported_profile)
                end
            end);
        Error -> Error
    end.

admit(Instance, Options, Context, Command) ->
    case validate_submission(Command, Options) of
        {ok, _} ->
            case authorize_unpaused(Options, Context, Command) of
                Decision when Decision =:= ok; Decision =:= hold ->
                    %% A delayed start holds the run first; its admission happens then.
                    start_with(Options, Context, Command, loom_delay:wrap(Options, Command,
                        held(Decision, Options, Context, Command,
                        loom_flow:wrap(Options, Context, Command, fun(Project) ->
                            loom_instance:start_project(Instance, Project, loom_workflow:tasks(Project))
                        end))));
                Error -> replayed(Options, Context, Command, Error)
            end;
        Error -> Error
    end.
%% Correlation must be derived and approved by the host, not inferred from input.
%% Replayed submissions still recheck current authority for the full command.
authorize_submission(Options, Context, Command) ->
    case loom_authorization:check(Options, submit, Context, Command) of
        ok -> case maps:is_key(session, Command) of
            true -> loom_authorization:check(Options, correlate_session, Context, Command);
            false -> ok
        end;
        Error -> Error
    end.
start_with(Options, Context, Command, Start) ->
    %% Pin the current accounting mode, while keeping the data builder pure for
    %% offline legacy import. Coordinators still read the durable limit at admission.
    %% A child arrives with its parent's worker build; others take the current one.
    %% A ramp (loom_worker_build) sends a share of the others to its build.
    {Build, Ramp} = case maps:find(worker_build, Options) of
        {ok, B} -> {B, null};
        error -> loom_worker_build:assign(Options, maps:get(scope, Context), maps:get(command_id, Command))
    end,
    BuildOptions = loom_trace:attach(Options#{budget_microunits => loom_budget_control:limit(Options),
        worker_build => Build, worker_build_ramp => Ramp}, maps:get(tracing, Options, false)),
    Project = loom_workflow:build(BuildOptions, Context, Command),
    Store = loom_services:store(Options),
    case unexpired(Options, Context, Command, Project, Store) of
        {ok, Existing} -> submitted(Existing, Project);
        none -> start_new(Options, Context, Project, Store, Start)
    end.

%% The run this submission deduplicates to: the one with its ID, or, under an
%% idempotency window, the previous bucket's run while its window lasts.
unexpired(Options, Context, Command, Project, Store) ->
    case loom_store:get(Store, projects, Project#project.id) of
        {ok, Existing} -> {ok, Existing};
        {error, not_found} ->
            case maps:find(idempotency_window_ms, Command) of
                {ok, Window} ->
                    Now = maps:get(created_at, loom_workflow:metadata(Project)),
                    Previous = loom_workflow:windowed_id(maps:get(instance_id, Options), maps:get(scope, Context),
                        maps:get(command_id, Command), Window, Now div Window - 1),
                    case loom_store:get(Store, projects, Previous) of
                        {ok, Earlier} ->
                            case maps:get(created_at, loom_workflow:metadata(Earlier)) + Window > Now of
                                true -> {ok, Earlier};
                                false -> none
                            end;
                        _ -> none
                    end;
                error -> none
            end
    end.

start_new(Options, Context, Project, Store, Start) ->
    case loom_store:get(Store, projects, Project#project.id) of
        {ok, Existing} -> submitted(Existing, Project);
        {error, not_found} ->
            case submission_ready(Options, Context, Project) of
                ok ->
                    case Start(Project) of
                        {ok, _} -> submitted(Project, Project);
                        {error, #{code := _}} = Refused -> Refused;
                        {error, {already_started, _}} ->
                            {ok, Existing} = loom_store:get(Store, projects, Project#project.id), submitted(Existing, Project);
                        _ -> loom_workflow:error_result(unavailable)
                    end;
                Error -> Error
            end
    end.
submission_ready(O,C,P) ->
    S=loom_services:store(O),
    case loom_store:read_transaction(S,fun()->loom_lifecycle:admission(S,P) end) of
        ok -> case loom_child_runs:authorize(O,C,P) of
            ok->loom_recovery:admit(O,P); Error->Error end;
        Error->Error
    end.
submitted(Existing, Project) ->
    case {loom_workflow:metadata(Existing), loom_workflow:metadata(Project)} of
        {#{digest := Digest}, #{digest := Digest}} ->
            {ok, #{schema_version => 1, workflow_id => Existing#project.id}};
        _ -> loom_workflow:error_result(idempotency_conflict)
    end.

decide_gate_call(Instance, Context, Command) -> command(gate_decision, Instance, Context, Command).
signal(Instance, Context, Command) -> loom_api:command(fun() -> command(signal, Instance, Context, Command) end).
cancel_call(Instance, Context, Command) -> command(cancel, Instance, Context, Command).
pause(Instance, Context, Command) -> loom_api:command(fun() -> command(pause, Instance, Context, Command) end).
unpause(Instance, Context, Command) -> loom_api:command(fun() -> command(unpause, Instance, Context, Command) end).
resolve_step(Instance, Context, Command) -> loom_api:command(fun() -> command(resolve_step, Instance, Context, Command) end).
reschedule_timer(Instance, Context, Command) -> loom_api:command(fun() -> command(reschedule_timer, Instance, Context, Command) end).
set_breakpoints(Instance, Context, Command) -> loom_api:command(fun() -> command(set_breakpoints, Instance, Context, Command) end).
answer(Instance, Context, Command) -> loom_api:command(fun() -> command(answer, Instance, Context, Command) end).
command(Type, Instance, Context, Command) ->
    case loom_workflow:boundary(Type, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance),
            apply_command(Type, fun() -> loom_instance:service(Instance, loom_project_sup_sup) end, Options, Context, Command);
        Error -> Error
    end.

%% A signal or cancel Loom sends on its own (an event, a message, a waitpoint, a
%% request), not one an operator decided on a revision they read: it carries no
%% `expected_revision` and acts on the run as it is, so a run making progress
%% never refuses it. A signal may name the wait it is for (`wait_key`), which the
%% step must still be at.
deliver(Type, Registry, Options, Context, Command) when Type =:= signal; Type =:= cancel ->
    deliver(Type, Registry, Options, Context, Command, 20).

%% The coordinator tries a few times itself; a run that still moved on every time
%% is asked again. A refused command changed nothing.
deliver(Type, Registry, Options, Context, Command, Tries) ->
    Result = loom_api:command(fun() ->
        apply_command(Type, fun() -> loom_services:resolve({loom_service, Registry, loom_project_sup_sup}) end,
            Options, Context, Command)
    end),
    case Result of
        {error, #{code := stale_revision}} when Tries > 1 ->
            timer:sleep(10), deliver(Type, Registry, Options, Context, Command, Tries - 1);
        _ -> Result
    end.

apply_command(Type, Service, Options, Context, Command) ->
    loom_telemetry:span(Options, Type, fun() ->
        case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Command)) of
            {ok, Project} ->
                Manager = Service(),
                case loom_project_sup_sup:project_pid(Manager, Project#project.id) of
                    {ok, Sup} ->
                        {loom_project_coordinator, Coordinator, _, _} = lists:keyfind(loom_project_coordinator, 1,
                            supervisor:which_children(Sup)),
                        gen_server:call(Coordinator, {workflow_command, Type, Context, Command}, 10000);
                    _ ->
                        %% Terminal workflows need no live coordinator, but
                        %% an identical command receipt remains queryable.
                        case loom_workflow:prepare_command(Type, Project, Context, Command, Options) of
                            {ok, Reply, _, replay} -> {ok, Reply};
                            {ok, Reply, Prepared, cancel_admission} ->
                                %% Suspended runs have no coordinator after
                                %% restart. Retirement needs only the durable
                                %% revision and settled-effect checks.
                                Audit = #{<<"actor_id">> => maps:get(id, maps:get(actor, Context)),
                                    <<"command_id">> => maps:get(command_id, Command),
                                    <<"expected_revision">> => maps:get(expected_revision, Command,
                                        maps:get(revision, loom_workflow:metadata(Prepared))),
                                    <<"reason">> => maps:get(reason, Command)},
                                case loom_admission_hold:cancel(Prepared, Options, Audit) of
                                    {ok, _} -> {ok, Reply};
                                    Error -> Error
                                end;
                            {ok, Reply, Prepared, cancel_held} ->
                                Audit = #{<<"actor_id">> => maps:get(id, maps:get(actor, Context)),
                                    <<"command_id">> => maps:get(command_id, Command),
                                    <<"reason">> => maps:get(reason, Command)},
                                case cancel_held(Prepared, Options, Audit) of
                                    {ok, _} -> {ok, Reply};
                                    Error -> Error
                                end;
                            {ok, Reply, Prepared, {resolve_uncertain, _, _, _, _} = Resolve} ->
                                case loom_reconciler:resolve(Prepared, Options, Context, Command, Resolve) of
                                    {ok, _} -> {ok, Reply};
                                    Error -> Error
                                end;
                            {error, _} = Error -> Error;
                            _ -> loom_workflow:error_result(unavailable)
                        end
                end;
            Error -> Error
        end
    end).

%% Public lifecycle/durability boundary; internal callbacks retain exceptions.
report_attempt(Instance, Context, Value) ->
    loom_api:command(fun() -> report_attempt_call(Instance, Context, Value) end).

create_schedule(Instance, Context, Value) ->
    loom_api:command(fun() -> create_schedule_call(Instance, Context, Value) end).

set_schedule(Instance, Context, Value) ->
    loom_api:command(fun() -> set_schedule_call(Instance, Context, Value) end).

trigger_schedule(Instance, Context, Value) ->
    loom_api:command(fun() -> trigger_schedule_call(Instance, Context, Value) end).

backfill_schedule(Instance, Context, Value) ->
    loom_api:command(fun() -> loom_schedule:call(backfill_schedule, Instance, Context, Value) end).

set_budget(Instance, Context, Value) ->
    loom_api:command(fun() -> set_budget_call(Instance, Context, Value) end).

set_outstanding_capacity(Instance, Context, Value) ->
    loom_api:command(fun() -> set_outstanding_capacity_call(Instance, Context, Value) end).

set_capacity(Instance, Context, Value) ->
    loom_api:command(fun() -> set_capacity_call(Instance, Context, Value) end).

bulk_retry(Instance, Context, Value) ->
    loom_api:command(fun() -> bulk_retry_call(Instance, Context, Value) end).

bulk_cancel(Instance, Context, Value) ->
    loom_api:command(fun() -> bulk_cancel_call(Instance, Context, Value) end).

recover_build(Instance, Context, Value) ->
    loom_api:command(fun() -> loom_bulk:recover_build(Instance, Context, Value) end).

bulk_select(Instance, Context, Value) ->
    loom_api:command(fun() -> loom_bulk:select(Instance, Context, Value) end).

submit(Instance, Context, Value) ->
    loom_api:command(fun() -> submit_call(Instance, Context, Value) end).

%% Submit the recorded definition of a readable run again as a new run, with the
%% original input unless one is given. The caller needs read access to the run
%% and submit authority for the new one; the new run reports replayed_from.
replay(Instance, Context, Value) ->
    loom_api:command(fun() -> replay_call(Instance, Context, Value) end).

replay_call(Instance, Context, Command) ->
    case loom_workflow:boundary(replay, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance),
            Id = maps:get(workflow_id, Command),
            case loom_workflow:lookup(Options, Context, Id) of
                {ok, P} ->
                    case loom_authorization:check(Options, read, Context, #{workflow_id => Id}) of
                        ok ->
                            W = loom_workflow:metadata(P), Original = maps:get(submission, W),
                            CommandId = maps:get(command_id, Command),
                            Replay = (maps:with([priority, tags, session], Original))#{schema_version => 1,
                                command_id => CommandId, host_run_id => maps:get(host_run_id, Command, CommandId),
                                definition => maps:get(definition, Original),
                                input => maps:get(input, Command, maps:get(input, Original))},
                            submit_call_with(Instance, Options#{replayed_from => Id}, Context, Replay);
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

%% Run a finished run again from one step: that step and every step after it run
%% again, the others keep their recorded results (loom_rewind). Same authority as
%% replay; the new run reports rewound_from and which steps it reused.
rewind(Instance, Context, Value) ->
    loom_api:command(fun() -> rewind_call(Instance, Context, Value) end).

%% Rewind that also reruns the `Also` source steps (loom_bulk build recovery).
rewind_with(Instance, Context, Command, Also) ->
    loom_api:command(fun() -> rewind_call(Instance, Context, Command, Also) end).

rewind_call(Instance, Context, Command) -> rewind_call(Instance, Context, Command, []).

rewind_call(Instance, Context, Command, Also) ->
    case loom_workflow:boundary(rewind, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance),
            Id = maps:get(workflow_id, Command),
            case loom_workflow:lookup(Options, Context, Id) of
                {ok, P} ->
                    case loom_authorization:check(Options, read, Context, #{workflow_id => Id}) of
                        ok ->
                            W = loom_workflow:metadata(P), Original = maps:get(submission, W),
                            Inputs = maps:get(step_inputs, Command, []),
                            case corrected(maps:get(definition, Original), Inputs) of
                                {ok, Definition} ->
                                    %% A step given a corrected input runs again, with what depends on it.
                                    Corrected = [S || #{step_id := S} <- Inputs],
                                    case loom_rewind:plan(P, maps:get(step_id, Command), maps:get(journal, Command, reuse),
                                            loom_services:store(Options), Also ++ Corrected,
                                            maps:get(allow_active, Command, false)) of
                                        {ok, Plan} ->
                                            CommandId = maps:get(command_id, Command),
                                            Rewind = (maps:with([priority, tags, session], Original))#{schema_version => 1,
                                                command_id => CommandId, host_run_id => maps:get(host_run_id, Command, CommandId),
                                                definition => Definition, input => maps:get(input, Original)},
                                            case submit_call_with(Instance, Options#{rewind => Plan#{workflow_id => Id,
                                                    corrected => lists:sort(Corrected)}}, Context, Rewind) of
                                                {ok, Reply} -> {ok, Reply#{reused_steps => maps:get(reused, Plan),
                                                    rerun_steps => maps:get(rerun, Plan)}};
                                                Error -> Error
                                            end;
                                        Error -> Error
                                    end;
                                Error -> Error
                            end;
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

%% The recorded definition with corrected inputs for the named steps: steps
%% that take an input (operation, service, child and map steps).
corrected(Definition, []) -> {ok, Definition};
corrected(Definition, Inputs) ->
    Steps = maps:get(steps, Definition),
    Kinds = maps:from_list([{Id, Kind} || #{id := Id, kind := Kind} <- Steps]),
    Found = [{S, maps:find(S, Kinds)} || #{step_id := S} <- Inputs],
    case {[S || {S, error} <- Found],
          [S || {S, {ok, K}} <- Found, not lists:member(K, [operation, service, child, map])]} of
        {[_ | _], _} -> loom_workflow:error_result(unknown_step);
        {[], [_ | _]} -> loom_workflow:error_result(step_input_not_supported);
        {[], []} ->
            New = maps:from_list([{S, I} || #{step_id := S, input := I} <- Inputs]),
            {ok, Definition#{steps => [case maps:find(Id, New) of
                {ok, Input} -> Step#{input => Input};
                error -> Step
            end || Step = #{id := Id} <- Steps]}}
    end.

submit_call_with(Instance, Options, Context, Command) ->
    case loom_workflow:boundary(submission, Context, Command) of
        ok -> admit(Instance, Options, Context, Command);
        Error -> Error
    end.

decide_gate(Instance, Context, Value) ->
    loom_api:command(fun() -> decide_gate_call(Instance, Context, Value) end).

cancel(Instance, Context, Value) ->
    loom_api:command(fun() -> cancel_call(Instance, Context, Value) end).

reconcile(Instance, Context, Value) ->
    loom_api:command(fun() -> reconcile_call(Instance, Context, Value) end).

cancel_effect(Instance, Context, Value) ->
    loom_api:command(fun() -> cancel_effect_call(Instance, Context, Value) end).

resume(Instance, Context, Value) ->
    loom_api:command(fun() -> resume_call(Instance, Context, Value) end).

retry(Instance, Context, Value) ->
    loom_api:command(fun() -> retry_call(Instance, Context, Value) end).

schedule_retry(Instance, Context, Value) ->
    loom_api:command(fun() -> schedule_retry_call(Instance, Context, Value) end).

cancel_retry(Instance, Context, Value) ->
    loom_api:command(fun() -> cancel_retry_call(Instance, Context, Value) end).

correct_usage(Instance, Context, Value) ->
    loom_api:command(fun() -> correct_usage_call(Instance, Context, Value) end).

%% Authorization first, so a pause is not revealed to callers who cannot submit.
%% Children of an already admitted parent, and the successor a run continues
%% as, are exempt: pausing a definition must not hold or fail runs that were
%% started before the pause. A detached spawn starts an independent run, which
%% the pause holds or refuses like any new one.
authorize_unpaused(Options, Context, Command) ->
    case authorize_submission(Options, Context, Command) of
        ok ->
            case maps:is_key(orchestrated_parent, Options) orelse maps:is_key(continued_from, Options) of
                true -> ok;
                false ->
                    case loom_definition_pause:admission(Options, Context, maps:get(name, maps:get(definition, Command))) of
                        run -> ok;
                        hold -> hold;
                        reject -> loom_workflow:error_result(definition_paused)
                    end
            end;
        Error -> Error
    end.

%% A definition paused to reject new runs still answers a submission that
%% repeats one accepted before the pause with its receipt: a client retrying a
%% lost reply must learn its run exists. Only a new run is refused.
replayed(Options, Context, Command, {error, #{code := definition_paused}} = Refused) ->
    start_with(Options, Context, Command, fun(_) -> Refused end);
replayed(_, _, _, Error) -> Error.

%% A run is held by a delayed start, a definition pause or flow control.
%% The run was read before this commit: if it changed since (its hold ended
%% and it started, say), the cancel is refused as stale for the caller to read
%% it again, not raised.
cancel_held(Prepared, Options, Audit) ->
    try
        case maps:get(hold, loom_workflow:metadata(Prepared)) of
            #{kind := delay} -> loom_delay:cancel_held(Prepared, Options, Audit);
            #{kind := flow} -> loom_flow:cancel_held(Prepared, Options, Audit);
            _ -> loom_definition_pause:cancel_held(Prepared, Options, Audit)
        end
    catch
        error:stale_revision -> loom_workflow:error_result(stale_revision);
        error:{transaction_aborted, {stale_revision, _}} -> loom_workflow:error_result(stale_revision)
    end.

%% A held submission is stored without starting; if the pause ended in the
%% meantime the normal start runs instead.
held(ok, _, _, _, Start) -> Start;
held(hold, Options, Context, Command, Start) ->
    Name = maps:get(name, maps:get(definition, Command)),
    fun(Project) ->
        case loom_definition_pause:hold(Options, Context, Name, Project) of
            run -> Start(Project);
            Other -> Other
        end
    end.

%% The definition, then the input against the definition's input_schema.
validate_submission(Command, Options) ->
    Definition = maps:get(definition, Command),
    case validate_definition(Definition, Options) of
        {ok, _} = Ok ->
            case maps:find(input_schema, Definition) of
                error -> Ok;
                {ok, Schema} ->
                    case loom_input_schema:check(Schema, maps:get(input, Command, null)) of
                        ok -> Ok;
                        {error, Path, Reason} -> {error, #{schema_version => 1, code => invalid_input,
                            path => [input | Path], reason => Reason}}
                    end
            end;
        Error -> Error
    end.

%% The trusted registry, then the instance's rate limiters for declared steps.
validate_definition(Definition, Options) ->
    case loom_protocol:validate_definition(Definition, maps:get(operations, Options, #{})) of
        {ok, _} = Ok ->
            case [E || {error, _} = E <- [loom_rate_limit:check_definition(Definition, Options),
                    loom_step_cache:check_definition(Definition, Options),
                    loom_service_call:check_definition(Definition, Options),
                    loom_circuit_breaker:check_definition(Definition, Options),
                    loom_saga:check_definition(Definition, Options)]] of
                [] -> Ok;
                [Error | _] -> Error
            end;
        Error -> Error
    end.
