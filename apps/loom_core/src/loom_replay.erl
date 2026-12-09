%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Replay checking: run a journaled step's code again, as it is now, against
%% what a recorded attempt of a real run journaled, with no effects and nothing
%% written. Each journal request the code makes is answered from the recorded
%% entries (results, waits, patch markers), after normalizing and digesting it
%% as a real begin does, so a call whose key, kind, effect or input changed is
%% found before the code is deployed (a real attempt would get
%% journal_divergence). Replay stops where the recording ends: at a call not
%% recorded yet, a pause still waiting, or a divergence.
-module(loom_replay).
-include_lib("loom_store/include/loom_store.hrl").
-export([bundle/4, check/5, answer/4]).

%% The recorded attempt's envelope (the code's input) and the step's status.
bundle(Instance, Context, WorkflowId, StepId) ->
    with_step(Instance, Context, WorkflowId, StepId, fun(Store, P, TaskId) ->
        Recorded = [E || E = #execution{task_id = T, result = #{intent := _}}
            <- loom_store:workflow_records(Store, executions, WorkflowId), T =:= TaskId],
        case lists:sort(fun(A, B) -> A#execution.attempt =< B#execution.attempt end, Recorded) of
            [] -> loom_workflow:error_result(no_recorded_attempt);
            Sorted ->
                Envelope = maps:get(intent, (lists:last(Sorted))#execution.result),
                {ok, #{schema_version => 1, workflow_id => WorkflowId, step_id => StepId,
                    step_status => status(P, TaskId), envelope => Envelope,
                    recorded_entries => length(recorded(entries(Store, WorkflowId, TaskId)))}}
        end
    end).

%% One answer: `request` (a journal begin, as an SDK sends it) after the keys in
%% `requested`, or `done` once the code returned.
check(Instance, Context, WorkflowId, StepId, Body) ->
    with_step(Instance, Context, WorkflowId, StepId, fun(Store, P, TaskId) ->
        Entries = maps:from_list([{maps:get(key, D), D} || D <- entries(Store, WorkflowId, TaskId)]),
        Requested = maps:get(requested, Body, []),
        case answer(Entries, lists:member(status(P, TaskId), [completed, failed]), Requested, Body) of
            #{reason := diverged, divergence := #{reason := not_recorded}} = Diverged ->
                unrecorded(Store, P, TaskId, Entries, Requested, Body, Diverged);
            Answer -> {ok, Answer}
        end
    end).

%% A spawn the step may not make is refused without being recorded, so one the
%% recording lacks is answered with that refusal, as a real attempt would be.
unrecorded(Store, P, TaskId, Entries, Requested, #{request := #{kind := spawn, child := Name} = Request}, Diverged) ->
    Started = length([K || K := #{kind := spawn} <- Entries, lists:member(K, Requested)]),
    case loom_journal:spawn_allowed(Store, P, loom_workflow:step(P, TaskId), Name,
            maps:get(detached, Request, false), Started) of
        ok -> {ok, Diverged};
        Refused -> Refused
    end;
unrecorded(_, _, _, _, _, _, Diverged) -> {ok, Diverged}.

%% Pure: what the recorded journal says to this request. A finished step's
%% journal is complete, so any call it lacks is a divergence; an unfinished
%% one's ends at the frontier, where new calls are expected once every recorded
%% entry has been reached.
answer(Entries, Finished, Requested, #{done := true}) ->
    Unused = [K || K <- recorded_keys(Entries), not lists:member(K, Requested)],
    case Finished andalso Unused =/= [] of
        true -> #{status => diverged, divergences => [#{key => K, reason => not_requested} || K <- Unused]};
        false -> #{status => ok, divergences => []}
    end;
answer(Entries, Finished, Requested, #{request := #{key := Key} = Request}) ->
    Pending = [K || K <- recorded_keys(Entries), not lists:member(K, Requested), K =/= Key],
    case {loom_journal:replay_spec(Request), maps:find(Key, Entries)} of
        {respond, _} -> #{state => completed};
        {{error, #{code := Code}}, _} -> diverged(Key, Code, #{});
        %% A patch marker the recording lacks: true at the frontier, false (the
        %% old path) while the run has recorded calls still ahead, as a real
        %% attempt answers.
        {{ok, patch, _, _}, error} -> #{state => completed, result => Pending =:= []};
        {{ok, _, _, _}, error} when Finished; Pending =/= [] -> diverged(Key, not_recorded, #{});
        {{ok, _, _, _}, error} -> #{state => stop, reason => frontier, key => Key};
        {{ok, Kind, Effect, Digest}, {ok, D}} ->
            Recorded = maps:with([kind, effect], D),
            case D of
                #{kind := K} when K =/= Kind -> diverged(Key, kind_changed, Recorded);
                #{effect := E} when E =/= Effect -> diverged(Key, effect_changed, Recorded);
                #{input_digest := I} when I =/= Digest -> diverged(Key, input_changed, Recorded);
                #{status := S} when S =:= completed; S =:= failed; S =:= uncertain ->
                    (maps:with([wait_outcome], D))#{state => S, result => maps:get(result, D, null)};
                %% In flight, waiting or between tries when recorded: the recording ends here.
                _ -> #{state => stop, reason => frontier, key => Key}
            end
    end;
answer(_, _, _, _) -> diverged(null, invalid_request, #{}).

diverged(Key, Reason, Recorded) ->
    #{state => stop, reason => diverged, divergence => #{key => Key, reason => Reason, recorded => Recorded}}.

%% Entries the code itself asked for: not the engine's backoff pauses (`#circuit`,
%% `#retry`), not where a pause or breakpoint held the step at a call
%% (`<key>#pause:<command>`), not copies a rewind carried over that this run
%% never asked for (still marked `rewound`), and not patch markers, which code
%% drops once old runs finished.
recorded(Rows) -> [D || D = #{kind := K} <- Rows, not lists:member(K, [circuit, retry, patch]),
    not paused(D), not maps:get(rewound, D, false)].
paused(#{kind := wait, signal_name := Signal}) -> Signal =:= loom_journal:pause_signal();
paused(_) -> false.
recorded_keys(Entries) -> [K || #{key := K} <- recorded(maps:values(Entries))].

entries(Store, WorkflowId, TaskId) ->
    [D || #journal_entry{data = D} <- loom_store:journal_entries(Store, WorkflowId, TaskId)].

status(P, TaskId) -> maps:get(TaskId, maps:get(statuses, loom_workflow:metadata(P)), pending).

with_step(Instance, Context, WorkflowId, StepId, Fun) ->
    Options = loom_instance:options(Instance),
    case loom_workflow:lookup(Options, Context, WorkflowId) of
        {ok, P} ->
            case loom_authorization:check(Options, read, Context, #{workflow_id => WorkflowId}) of
                ok ->
                    case maps:find(StepId, maps:get(task_ids, loom_workflow:metadata(P))) of
                        {ok, TaskId} -> Fun(loom_services:store(Options), P, TaskId);
                        error -> loom_workflow:error_result(not_found)
                    end;
                Error -> Error
            end;
        Error -> Error
    end.
