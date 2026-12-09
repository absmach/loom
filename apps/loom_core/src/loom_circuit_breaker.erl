%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Circuit breakers: stop sending work to a dependency that keeps failing, for
%% every run of the instance at once, and try it again later with one probe.
%%
%%   circuit_breakers => #{<<"openai">> => #{failure_threshold => 5, window_ms => 60000,
%%                                          open_ms => 30000, max_open_ms => 600000}}
%%
%% A breaker is `closed` until `failure_threshold` failures (default 5) happen
%% within `window_ms` (default 60 s) with no success between them. It is then
%% `open` for `open_ms` (default 30 s): attempts that use it wait at dispatch
%% instead of failing, so they spend neither attempts nor budget, or, with
%% `when_open => fail`, fail at once with reason `circuit_open`. After `open_ms`
%% it is `half_open`: up to `probes` attempts (default 1) go through. A probe's
%% success closes it and every waiting step is asked again; its failure opens it
%% again, for twice as long each time up to `max_open_ms` (default `open_ms`). A
%% probe that never reports frees its slot after `probe_timeout_ms` (default
%% 60 s); one whose step runs nothing after all (a rate-limit wait, a denied
%% admission) frees it at once (release/4).
%%
%% Operation steps declare `circuit_breaker => Name`; journaled code names one on
%% a call (`circuit_breaker` on journal_begin), so one breaker can guard a model
%% provider wherever it is called. A failure is an attempt that failed
%% definitely without `retryable: false`, whose code threw (`executor_failed`) or
%% that outlived its step timeout; for a call, such an attempt ending while the
%% call was open. A completed attempt, or a call committed `completed`, is a
%% success. Cancellations, lost workers, unresolved effects, attempts never
%% started, capacity or budget refusals and failures the code recorded for a
%% call (`StepFailure`) count for neither side.
%%
%% Operators read breakers with list/2 and force one `open` (pause that
%% dependency everywhere) or `closed`, or return it to `auto`, with set/3
%% (`manage_circuit_breakers`). The state lives in one row per breaker, written
%% under the store's writer lock with the attempt outcome that changes it. A
%% breaker opening records a `circuit_opened` notification for the run whose
%% failure opened it, when the host asks for that type.
-module(loom_circuit_breaker).
-include_lib("loom_store/include/loom_store.hrl").
-export([valid/1, check_definition/2, admit/4, release/4, acquire/4, observe/5, called/5, flush/0,
    list/2, set/3, result/3]).

-define(MAX_BREAKERS, 64).
-define(DEFAULTS, #{failure_threshold => 5, window_ms => 60000, open_ms => 30000,
    probes => 1, probe_timeout_ms => 60000, when_open => wait}).
%% While half open, waiters ask again at least this often.
-define(HALF_OPEN_RECHECK_MS, 5000).
%% A forced-open breaker has no end: waiters ask again this often (and on change).
-define(FORCED_RECHECK_MS, 60000).

%% Instance configuration.
valid(Breakers) when is_map(Breakers), map_size(Breakers) =< ?MAX_BREAKERS ->
    lists:all(fun({Name, C}) -> id(Name) andalso valid_breaker(C) end, maps:to_list(Breakers));
valid(_) -> false.

valid_breaker(C) when is_map(C) ->
    #{failure_threshold := F, window_ms := W, open_ms := O, probes := P, probe_timeout_ms := T, when_open := When} =
        Full = config(C),
    Max = maps:get(max_open_ms, Full),
    lists:all(fun(K) -> lists:member(K, [failure_threshold, window_ms, open_ms, max_open_ms, probes,
            probe_timeout_ms, when_open]) end, maps:keys(C))
        andalso int(F, 1, 1000) andalso int(W, 1000, 86400000) andalso int(O, 1000, 86400000)
        andalso int(Max, O, 86400000) andalso int(P, 1, 16) andalso int(T, 1000, 86400000)
        andalso lists:member(When, [wait, fail]);
valid_breaker(_) -> false.

int(V, Min, Max) -> is_integer(V) andalso V >= Min andalso V =< Max.

config(C) ->
    Full = maps:merge(?DEFAULTS, C),
    Full#{max_open_ms => maps:get(max_open_ms, C, maps:get(open_ms, Full))}.

breakers(Options) -> maps:get(circuit_breakers, Options, #{}).

%% Submission-time check: every step's breaker is configured. Walks child, map,
%% spawn and failure-handler definitions too.
check_definition(Definition, Options) ->
    case problems(Definition, breakers(Options)) of
        [] -> ok;
        [{Path, Reason} | _] -> {error, #{schema_version => 1, code => invalid_input, path => Path, reason => Reason}}
    end.

problems(Definition, Breakers) ->
    Steps = maps:get(steps, Definition, []),
    [{[steps, Id, circuit_breaker], {unknown_circuit_breaker, Name}}
        || #{id := Id, circuit_breaker := Name} <- Steps, not maps:is_key(Name, Breakers)]
        ++ lists:append(
            [problems(D, Breakers) || #{kind := Kind, definition := D} <- Steps, Kind =:= child orelse Kind =:= map] ++
            [problems(D, Breakers) || #{spawn := #{definitions := Defs}} <- Steps, #{definition := D} <- Defs] ++
            [problems(H, Breakers) || {ok, H} <- [maps:find(on_failure, Definition)]]).

%% Dispatch admission for an operation step, inside the caller's transaction:
%% ok, {wait, RetryAtUnixMs, [Name]}, {fail, Name} or {error, Reason}.
admit(Options, Project, Task, Store) ->
    Step = loom_workflow:step(Project, Task#task.id),
    case maps:find(circuit_breaker, Step) of
        error -> ok;
        {ok, Name} ->
            Now = loom_clock:now_ms(),
            case take(Options, Store, Name, {step, Task#task.project_id, Task#task.id}, Now) of
                ok -> ok;
                {wait, Ms} -> {wait, Now + Ms, [Name]};
                Other -> Other
            end
    end.

%% A half-open breaker's probe belongs to an attempt that runs. A step that took
%% one but runs nothing now (it waits for a rate limit, or its admission was
%% denied for capacity or budget) gives it back in the same transaction, so
%% another attempt can probe at once instead of after probe_timeout_ms.
release(Options, Project, Task, Store) ->
    case maps:find(circuit_breaker, loom_workflow:step(Project, Task#task.id)) of
        {ok, Name} ->
            case maps:is_key(Name, breakers(Options)) of
                true ->
                    Row = read(Store, Name), Ref = {step, Task#task.project_id, Task#task.id},
                    Probes = maps:get(probes, Row, #{}),
                    case maps:is_key(Ref, Probes) of
                        true -> write(Store, Name, Row#{probes => maps:remove(Ref, Probes)}), wake_later(Options);
                        false -> ok
                    end;
                false -> ok
            end;
        error -> ok
    end.

%% A journaled call about to run, inside the caller's transaction: ok,
%% {wait, Ms}, {fail, Name} or {error, Reason}.
acquire(Options, Store, Name, {W, T, Key}) ->
    take(Options, Store, Name, {call, W, T, Key}, loom_clock:now_ms()).

take(Options, Store, Name, Ref, Now) ->
    case maps:find(Name, breakers(Options)) of
        error -> {error, circuit_breaker_not_configured};
        {ok, C} ->
            Config = config(C),
            Row = read(Store, Name),
            case admission(Row, Config, Ref, Now) of
                {ok, Next} -> write(Store, Name, Next), ok;
                {wait, Ms, Next} ->
                    write(Store, Name, Next),
                    case maps:get(when_open, Config) of
                        fail -> {fail, Name};
                        wait -> {wait, max(1, Ms)}
                    end
            end
    end.

admission(#{override := open} = Row, _, _, _) -> {wait, ?FORCED_RECHECK_MS, Row};
admission(#{override := closed} = Row, _, _, _) -> {ok, Row};
admission(#{state := closed} = Row, _, _, _) -> {ok, Row};
admission(#{state := open, retry_at_unix_ms := At} = Row, _, _, Now) when Now < At -> {wait, At - Now, Row};
admission(#{state := open} = Row, Config, Ref, Now) ->
    admission(Row#{state => half_open, probes => #{}, changed_at_unix_ms => Now}, Config, Ref, Now);
admission(#{state := half_open} = Row, Config, Ref, Now) ->
    Probes = maps:filter(fun(_, Expiry) -> Expiry > Now end, maps:get(probes, Row)),
    case maps:is_key(Ref, Probes) orelse map_size(Probes) < maps:get(probes, Config) of
        true -> {ok, Row#{probes => Probes#{Ref => Now + maps:get(probe_timeout_ms, Config)}}};
        false ->
            Free = lists:min(maps:values(Probes)) - Now,
            {wait, min(Free, ?HALF_OPEN_RECHECK_MS), Row#{probes => Probes}}
    end.

%% An attempt reached its outcome; called from loom_task in the commit that
%% records it. Counts the step's own breaker and every breaker-guarded call the
%% attempt left open.
observe(Options, Store, P, T = #task{worker_type = operation}, E = #execution{status = Status}) ->
    case map_size(breakers(Options)) > 0 andalso lists:member(Status, [completed, failed, uncertain, cancelled])
            andalso first_outcome(Store, E) of
        false -> ok;
        true ->
            Verdict = verdict(E),
            Step = case P of #project{planning_context = #{workflow := _}} -> loom_workflow:step(P, T#task.id); _ -> #{} end,
            Own = case maps:find(circuit_breaker, Step) of
                {ok, Name} -> [{Name, {step, T#task.project_id, T#task.id}, Verdict}];
                error -> []
            end,
            Calls = [{Name, {call, T#task.project_id, T#task.id, Key}, case Verdict of success -> neutral; V -> V end}
                || #journal_entry{data = #{status := open, attempt_id := A, circuit_breaker := Name, key := Key}}
                       <- loom_store:journal_entries(Store, T#task.project_id, T#task.id), A =:= E#execution.id],
            [record(Options, Store, Name, Ref, V, {P, T}) || {Name, Ref, V} <- Own ++ Calls],
            ok
    end;
observe(_, _, _, _, _) -> ok.

%% The execution is reaching an outcome in this commit (not written before).
first_outcome(Store, #execution{id = Id, status = Status}) ->
    case loom_store:get(Store, executions, Id) of
        {ok, #execution{status = Status}} -> false;
        _ -> true
    end.

verdict(#execution{status = completed}) -> success;
verdict(#execution{status = Status, result = Result}) when Status =:= failed; Status =:= uncertain ->
    R = maps:get(operation_result, Result, #{}),
    Reason = case maps:get(output, R, null) of #{<<"reason">> := Given} -> Given; _ -> null end,
    case {maps:get(outcome, R, none), maps:get(retryable, R, true), Reason} of
        %% The code threw, or the attempt outlived its step timeout.
        {_, _, Thrown} when Thrown =:= <<"executor_failed">>; Thrown =:= <<"step_timeout">> -> failure;
        {failed, false, _} -> neutral;
        {failed, _, <<"not_started">>} -> neutral;
        {failed, _, _} -> failure;
        %% No result (a lost worker) or an unresolved effect.
        _ -> neutral
    end;
verdict(_) -> neutral.

%% A guarded call's outcome recorded by the code (journal_commit): completed is a
%% success; a recorded failure only frees its probe.
called(Options, Store, Name, Ref, Outcome) ->
    case maps:is_key(Name, breakers(Options)) of
        true -> record(Options, Store, Name, Ref, case Outcome of completed -> success; _ -> neutral end, none);
        false -> ok
    end.

record(Options, Store, Name, Ref, Verdict, Source) ->
    case maps:find(Name, breakers(Options)) of
        error -> ok;
        {ok, C} ->
            Config = config(C), Now = loom_clock:now_ms(),
            Row = read(Store, Name),
            Probes = maps:remove(Ref, maps:get(probes, Row, #{})),
            Next = transition(Row#{probes => Probes}, Config, Verdict, Now),
            write(Store, Name, Next),
            case {maps:get(state, Row), maps:get(state, Next)} of
                {Same, Same} -> ok;
                {closed, open} -> opened(Options, Store, Name, Next, Source), wake_later(Options);
                _ -> wake_later(Options)
            end
    end.

transition(#{state := closed} = Row, _, success, _) -> Row#{failures => []};
transition(#{state := closed} = Row, Config, failure, Now) ->
    #{failure_threshold := Threshold, window_ms := Window, open_ms := Open} = Config,
    Failures = [Now | [F || F <- maps:get(failures, Row), F > Now - Window]],
    case length(Failures) >= Threshold of
        true -> open(Row, Open, length(Failures), 1, Now);
        false -> Row#{failures => lists:sublist(Failures, Threshold)}
    end;
transition(#{state := half_open} = Row, _, success, Now) ->
    Row#{state => closed, failures => [], probes => #{}, trips => 0, changed_at_unix_ms => Now};
transition(#{state := half_open} = Row, Config, failure, Now) ->
    Trips = maps:get(trips, Row, 1) + 1,
    Open = min(maps:get(max_open_ms, Config), maps:get(open_ms, Row, maps:get(open_ms, Config)) * 2),
    open(Row, Open, 1, Trips, Now);
transition(Row, _, _, _) -> Row.

open(Row, OpenMs, Failures, Trips, Now) ->
    Row#{state => open, failures => [], probes => #{}, open_ms => OpenMs, trips => Trips,
        opened_at_unix_ms => Now, retry_at_unix_ms => Now + OpenMs, changed_at_unix_ms => Now,
        opened_after_failures => Failures, opened_count => maps:get(opened_count, Row, 0) + 1}.

%% A `circuit_opened` notification for the run whose failure opened the breaker.
opened(Options, Store, Name, Row, {P = #project{planning_context = #{workflow := _}}, T}) ->
    case lists:member(circuit_opened, maps:get(notification_types, Options, [])) of
        false -> ok;
        true ->
            N0 = loom_notify:record(P, circuit_opened, T#task.id, {Name, maps:get(opened_count, Row)}, Options),
            Content = (N0#notification.content)#{circuit_breaker => #{name => Name,
                failures => maps:get(opened_after_failures, Row), trips => maps:get(trips, Row),
                opened_at_unix_ms => maps:get(opened_at_unix_ms, Row),
                retry_at_unix_ms => maps:get(retry_at_unix_ms, Row)}},
            case loom_store:get(Store, notifications, N0#notification.id) of
                {ok, _} -> ok;
                _ -> ok = loom_store:put(Store, notifications, N0#notification{content = Content})
            end
    end;
opened(_, _, _, _, _) -> ok.

%% Steps waiting at dispatch share the rate-wait group (loom_rate_limit); they
%% are told after the commit that changed a breaker (flush/0).
wake_later(Options) ->
    Pending = case get(loom_circuit_wake) of undefined -> []; L -> L end,
    put(loom_circuit_wake, lists:usort([maps:get(instance_id, Options) | Pending])), ok.

flush() ->
    case erase(loom_circuit_wake) of
        undefined -> ok;
        Instances -> [loom_rate_limit:changed(I) || I <- Instances], ok
    end.

read(Store, Name) ->
    case loom_store:get(Store, capacity_controls, {circuit_breaker, Name}) of
        {ok, #capacity_control{data = #{version := 1} = Row}} -> Row;
        _ -> #{version => 1, state => closed, override => auto, failures => [], probes => #{}, trips => 0,
            opened_count => 0, changed_at_unix_ms => null}
    end.

write(Store, Name, Row) ->
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {circuit_breaker, Name}, data = Row}).

%% Authorized read of every breaker and its state.
list(Instance, Context) ->
    Options = loom_instance:options(Instance),
    Checked = case loom_protocol:validate(context, Context) of
        {ok, _} -> loom_authorization:check(Options, observe_circuit_breakers, Context, #{});
        Invalid -> Invalid
    end,
    case Checked of
        ok ->
            Store = loom_services:store(Options), Now = loom_clock:now_ms(),
            Rows = loom_store:read_transaction(Store, fun() ->
                maps:map(fun(Name, _) -> read(Store, Name) end, breakers(Options))
            end),
            {ok, #{schema_version => 1, circuit_breakers =>
                [projection(Name, config(C), maps:get(Name, Rows), Now) || {Name, C} <- lists:sort(maps:to_list(breakers(Options)))]}};
        Error -> Error
    end.

projection(Name, Config, Row, Now) ->
    State = case maps:get(state, Row) of
        open -> case Now >= maps:get(retry_at_unix_ms, Row) of true -> half_open; false -> open end;
        S -> S
    end,
    Effective = case maps:get(override, Row) of auto -> State; Forced -> Forced end,
    Base = #{name => Name, state => Effective, automatic_state => State, override => maps:get(override, Row),
        recent_failures => length([F || F <- maps:get(failures, Row), F > Now - maps:get(window_ms, Config)]),
        probes_in_flight => map_size(maps:filter(fun(_, X) -> X > Now end, maps:get(probes, Row))),
        opened_count => maps:get(opened_count, Row, 0), changed_at_unix_ms => maps:get(changed_at_unix_ms, Row),
        config => maps:with([failure_threshold, window_ms, open_ms, max_open_ms, probes, probe_timeout_ms, when_open], Config)},
    case maps:get(state, Row) of
        closed -> Base;
        _ -> Base#{opened_at_unix_ms => maps:get(opened_at_unix_ms, Row), retry_at_unix_ms => maps:get(retry_at_unix_ms, Row)}
    end.

%% Force one breaker `open` or `closed`, or return it to `auto`. Waiting steps
%% are asked again at once. An exact replay returns its receipt.
set(Instance, Context, Command) ->
    case loom_workflow:boundary(set_circuit_breaker, Context, Command) of
        ok ->
            loom_api:command(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, manage_circuit_breakers, Context,
                        #{instance_id => maps:get(instance_id, Options), command => Command}) of
                    ok ->
                        Reply = change(Options, Context, Command),
                        loom_rate_limit:changed(maps:get(instance_id, Options)),
                        Reply;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

change(Options, Context, Command) ->
    Store = loom_services:store(Options),
    Key = {circuit_breaker_command, maps:get(scope, Context), maps:get(command_id, Command)},
    {ok, Digest} = loom_protocol:digest(set_circuit_breaker, Command),
    Actor = actor(Context), Name = maps:get(circuit_breaker, Command),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, capacity_controls, Key) of
            {ok, #capacity_control{data = #{actor_id := Actor, digest := Digest, receipt := Receipt}}} -> {ok, Receipt};
            {ok, #capacity_control{data = #{actor_id := Other}}} when Other =/= Actor -> loom_workflow:error_result(forbidden);
            {ok, _} -> loom_workflow:error_result(idempotency_conflict);
            {error, not_found} ->
                case maps:is_key(Name, breakers(Options)) of
                    false -> loom_workflow:error_result(circuit_breaker_not_configured);
                    true ->
                        Now = loom_clock:now_ms(),
                        Row = read(Store, Name),
                        Override = maps:get(state, Command),
                        %% Back to auto after a forced open: the breaker probes before closing.
                        Next = case {maps:get(override, Row), Override, maps:get(state, Row)} of
                            {open, auto, closed} -> Row#{override => auto, state => open, probes => #{},
                                open_ms => maps:get(open_ms, config(maps:get(Name, breakers(Options)))),
                                opened_at_unix_ms => Now, retry_at_unix_ms => Now, changed_at_unix_ms => Now};
                            _ -> Row#{override => Override, changed_at_unix_ms => Now}
                        end,
                        write(Store, Name, Next),
                        Receipt = #{schema_version => 1, command_id => maps:get(command_id, Command),
                            instance_id => maps:get(instance_id, Options), actor_id => Actor,
                            circuit_breaker => Name, previous => maps:get(override, Row), current => Override,
                            reason => maps:get(reason, Command), accepted_at_unix_ms => Now},
                        ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key,
                            data = #{version => 1, actor_id => Actor, digest => Digest, receipt => Receipt}}),
                        {ok, Receipt}
                end
        end
    end).

%% The creating actor's receipt for one change; never reapplies it.
result(Instance, Context, Query) ->
    case loom_workflow:boundary(circuit_breaker_result, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, observe_circuit_breakers, Context, #{}) of
                    ok ->
                        Actor = actor(Context),
                        case loom_store:get(loom_services:store(Options), capacity_controls,
                                {circuit_breaker_command, maps:get(scope, Context), maps:get(command_id, Query)}) of
                            {ok, #capacity_control{data = #{actor_id := Actor, receipt := Receipt}}} -> {ok, Receipt};
                            _ -> loom_workflow:error_result(not_found)
                        end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

actor(Context) -> maps:get(id, maps:get(actor, Context)).

id(B) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 128
    andalso unicode:characters_to_binary(B, utf8, utf8) =:= B.
