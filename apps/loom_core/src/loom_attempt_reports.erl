%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Host-supplied, unverified evidence. Independent of execution and billing.
%% Audit and idempotency live and expire with the exact retained attempt.
-module(loom_attempt_reports).
-include_lib("loom_store/include/loom_store.hrl").
-export([submit/3, projection/2]).

submit(Instance, Context, Command) ->
    case loom_workflow:boundary(attempt_report, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance), Store = loom_services:store(Options),
            %% Host policy never runs inside the retryable storage transaction.
            case target(Options, Context, Command) of
                {ok, E} ->
                    Resource = #{command => Command, attempt => loom_workflow:attempt_evidence(E)},
                    case loom_authorization:check(Options, report_attempt, Context, Resource) of
                        ok ->
                            Result = loom_store:transaction(Store, fun() ->
                                case target(Options, Context, Command) of
                                    {ok, _} -> save(Store, Context, normalize(Command));
                                    Error -> Error
                                end
                            end),
                            ok = loom_store:sync(Store), Result;
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

target(Options, Context, #{workflow_id := Id, step_id := Step, attempt_id := Attempt}) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, P} ->
            Task = maps:get(Step, maps:get(task_ids, loom_workflow:metadata(P)), undefined),
            case loom_store:get(loom_services:store(Options), executions, Attempt) of
                {ok, E = #execution{project_id = Id, task_id = Task}} -> {ok, E};
                _ -> loom_workflow:error_result(not_found)
            end;
        Error -> Error
    end.

normalize(C) ->
    C1 = case maps:find(measurements, C) of
        {ok, M} -> C#{measurements => M#{counters => lists:sort(maps:get(counters, M))}};
        error -> C
    end,
    case maps:find(attribution, C1) of
        {ok, A} -> C1#{attribution => A#{identities => lists:sort(maps:get(identities, A))}};
        error -> C1
    end.

data(Store, Id) ->
    case loom_store:get(Store, activity, Id) of
        {ok, #activity{data = D}} -> D;
        {error, not_found} -> #{entries => [], next_sequence => 1}
    end.

empty() -> #{schema_version => 1, revision => 0,
    attribution => #{status => missing, identities => []}, history => []}.

projection(Store, Id) -> maps:get(attempt_report, data(Store, Id), empty()).

save(Store, Context, C = #{attempt_id := Id, command_id := CommandId, expected_revision := Expected}) ->
    D = data(Store, Id), R = maps:get(attempt_report, D, empty()),
    History = maps:get(history, R), Revision = maps:get(revision, R),
    {ok, Digest} = loom_protocol:digest(attempt_report, C),
    case [H || H = #{command_id := Key} <- History, Key =:= CommandId] of
        [#{digest := Digest, revision := N}] -> receipt(N, Digest, true);
        [_] -> loom_workflow:error_result(command_conflict);
        [] when Expected =/= Revision -> loom_workflow:error_result(stale_revision);
        [] when Revision >= 32 -> loom_workflow:error_result(report_limit_exceeded);
        [] ->
            At = loom_clock:now_ms(), Next = Revision + 1,
            Changes = maps:with([measurements, attribution], C),
            Effective = maps:merge(R, Changes),
            Entry0 = Changes#{revision => Next, command_id => CommandId, digest => Digest,
                actor_id => maps:get(id, maps:get(actor, Context)), reason => maps:get(reason, C),
                recorded_at_unix_ms => At},
            Entry = case maps:is_key(measurements, C) of
                true -> Entry0#{previous_measurements => loom_measurements:projection(Store, Id)};
                false -> Entry0
            end,
            Baseline = maps:get(baseline_measurements, R, loom_measurements:projection(Store, Id)),
            Saved = Effective#{revision => Next, baseline_measurements => Baseline,
                history => History ++ [Entry]},
            ok = loom_store:put(Store, activity, #activity{id = Id, data = D#{attempt_report => Saved}}),
            receipt(Next, Digest, false)
    end.

receipt(Revision, Digest, Duplicate) ->
    {ok, #{schema_version => 1, revision => Revision, digest => Digest, duplicate => Duplicate}}.
