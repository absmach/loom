%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Worker versioning. Remote workers report a `build_id` with discovery and claims.
%% An operator names the scope's current build; a run submitted while one is set
%% is pinned to it (workflow `worker_build`), and every remote attempt of a pinned
%% run is claimable only by workers of that build, so a deployment never moves a
%% running or paused run onto new code. Children inherit their parent's pin.
%%
%% A run with no pin (submitted while no build was current, or of a definition with
%% `versioning: auto_upgrade`) follows the current build: each of its attempts is
%% claimable by workers of the build current when a worker asks. With no current
%% build set, any worker claims any attempt, as before versioning.
%%
%% Continue-as-new, replay, schedules and triggers submit new runs, so they take
%% the current build. An old build has drained when listing runs with its
%% `worker_build` returns no active ones.
%%
%% Gradual rollout: a `ramp` names a candidate build and the percent of new
%% pinned runs that pin to it instead of the current build. The choice hashes the
%% scope and the submission's command ID, so a retried submission lands on the
%% same build. Each ramped run records its ramp (`worker_build_ramp`); when one
%% finishes completed or failed, the ramp counts it in the same commit. With a
%% `rollback` rule, a ramp whose finished runs reach `min_runs` with at least
%% `max_failure_percent` of them failed ends itself: new runs take the current
%% build again and the setting records `rolled_back`. Runs already on the ramp
%% build keep their pin (recover them with recover_build). Making the ramp build
%% current promotes it and ends the ramp. Runs with `versioning: auto_upgrade`,
%% and children (which take their parent's pin), are not ramped or counted.
-module(loom_worker_build).
-include_lib("loom_store/include/loom_store.hrl").
-export([set/3, get/3, result/3, current/2, ramping/2, assign/3, on_finish/4, scored/5, pin/2, required/2]).

-define(MAX, 9007199254740991).

set(Instance, Context, Command) ->
    case loom_workflow:boundary(set_worker_build, Context, Command) of
        ok -> loom_api:command(fun() -> change(loom_instance:options(Instance), Context, Command) end);
        Error -> Error
    end.

get(Instance, Context, Query) ->
    case loom_workflow:boundary(worker_build_query, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, observe_worker_build, Context, resource(Options, Context)) of
                    ok -> {ok, projection(Options, Context, setting(loom_services:store(Options), maps:get(scope, Context)))};
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% The creating actor's receipt for one change; never reapplies it.
result(Instance, Context, Query) ->
    case loom_workflow:boundary(worker_build_result, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, observe_worker_build, Context, resource(Options, Context)) of
                    ok ->
                        Key = {worker_build_command, maps:get(scope, Context), maps:get(command_id, Query)},
                        Actor = actor(Context),
                        case loom_store:get(loom_services:store(Options), capacity_controls, Key) of
                            {ok, #capacity_control{data = #{actor_id := Actor, receipt := Receipt}}} -> {ok, Receipt};
                            _ -> loom_workflow:error_result(not_found)
                        end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% The scope's current build, or null.
current(Options, Scope) -> maps:get(current, setting(loom_services:store(Options), Scope)).

%% The build the scope is ramping, or null.
ramping(Options, Scope) ->
    case maps:get(ramp, setting(loom_services:store(Options), Scope)) of
        #{build := Build} -> Build;
        _ -> null
    end.

%% The build a new top-level run takes, and the ramp that chose it (or null):
%% `Seed` is its submission's command ID.
assign(Options, Scope, Seed) ->
    S = setting(loom_services:store(Options), Scope),
    case maps:get(ramp, S) of
        #{build := Build, percent := Percent, id := Ramp} ->
            case bucket(Scope, Seed) < Percent of
                true -> {Build, Ramp};
                false -> {maps:get(current, S), null}
            end;
        _ -> {maps:get(current, S), null}
    end.

%% 0..99, stable for a scope and command ID.
bucket(#{application := A, tenant := T, resource := R}, Seed) ->
    <<N:32, _/binary>> = crypto:hash(sha256, iolist_to_binary([A, 0, T, 0, R, 0, Seed])),
    N rem 100.

%% Workflow metadata pinning a run being built (pure): submission resolves the
%% build into `Options` (the parent's for a child, else the current one or the
%% ramp's, with the ramp that chose it).
pin(Options, Definition) ->
    case {maps:get(versioning, Definition, pinned), maps:get(worker_build, Options, null)} of
        {pinned, Build} when is_binary(Build) ->
            case maps:get(worker_build_ramp, Options, null) of
                null -> #{worker_build => Build};
                Ramp -> #{worker_build => Build, worker_build_ramp => Ramp}
            end;
        _ -> #{}
    end.

%% Inside the commit of run `Updated` (previously `Prior`, or none): a ramped
%% run that just finished completed or failed is counted by its ramp, which may
%% roll itself back. Only a run that a worker of the ramp's build ran an attempt
%% of counts: one refused at admission, cancelled or never claimed says nothing
%% about the build. Returns the writes for that commit and the notifications
%% among them: a rollback records `build_rolled_back` for the run that caused it,
%% when the host asked for that type.
on_finish(Store, Prior, #project{status = Status} = Updated, Options) when Status =:= completed; Status =:= failed ->
    W = loom_workflow:metadata(Updated),
    Was = case Prior of #project{status = S} -> S; none -> none end,
    case {maps:get(worker_build_ramp, W, null), loom_workflow:terminal(Was)} of
        {null, _} -> {[], []};
        {_, true} -> {[], []};
        {Ramp, false} ->
            Scope = maps:get(scope, maps:get(context, W)),
            case setting(Store, Scope) of
                #{ramp := #{id := Ramp, build := Build} = R} = Setting ->
                    case ran_on(Store, Updated#project.id, Build) of
                        true -> counted(Setting, R, Status, Scope, Updated, Options);
                        false -> {[], []}
                    end;
                _ -> {[], []}
            end
    end;
on_finish(_, _, _, _) -> {[], []}.

ran_on(Store, Run, Build) ->
    lists:any(fun(#execution{result = #{remote_worker := #{worker_build := B}}}) -> B =:= Build; (_) -> false end,
        loom_store:workflow_records(Store, executions, Run)).

counted(Setting, R, Status, Scope, Updated, Options) ->
    Counted = R#{completed => maps:get(completed, R) + count(Status, completed),
        failed => maps:get(failed, R) + count(Status, failed)},
    settle(Setting, R, Counted, Scope, Updated, Options).

%% Inside the commit of a score for run `P` (loom_score): a run of the ramp
%% being judged by this score's name adds it to the ramp's scores, which may
%% roll it back. Returns the writes and notifications, as on_finish/4.
scored(Store, P, Name, Value, Options) ->
    W = loom_workflow:metadata(P),
    Scope = maps:get(scope, maps:get(context, W)),
    case {maps:get(worker_build_ramp, W, null), setting(Store, Scope)} of
        {null, _} -> {[], []};
        {Ramp, #{ramp := #{id := Ramp, rollback := #{score := #{name := Name}}} = R} = Setting} ->
            #{count := C, sum := S} = maps:get(scores, R, #{count => 0, sum => 0}),
            settle(Setting, R, R#{scores => #{count => C + 1, sum => S + Value}}, Scope, P, Options);
        _ -> {[], []}
    end.

settle(Setting, R, Counted, Scope, Updated, Options) ->
    Next = judge(Setting, Counted),
    Write = {capacity_controls, #capacity_control{id = {worker_build, Scope}, data = Next}},
    case {maps:get(ramp, Next), lists:member(build_rolled_back, maps:get(notification_types, Options, []))} of
        {null, true} ->
            N0 = loom_notify:record(Updated, build_rolled_back, undefined, {rollback, maps:get(id, R)}, Options),
            N = N0#notification{content = (N0#notification.content)#{worker_build =>
                maps:with([build, percent, completed, failed, scores, started_at_unix_ms, rolled_back_at_unix_ms],
                    maps:get(rolled_back, Next))}},
            {[Write, {notifications, N}], [N]};
        _ -> {[Write], []}
    end.

count(Status, Status) -> 1;
count(_, _) -> 0.

judge(Setting, #{rollback := #{min_runs := Min, max_failure_percent := Max}, completed := C, failed := F} = R)
        when C + F >= Min, F * 100 >= Max * (C + F) ->
    Now = loom_clock:now_ms(),
    Setting#{ramp => null, revision => maps:get(revision, Setting) + 1, changed_at_unix_ms => Now,
        actor_id => <<"loom">>,
        reason => iolist_to_binary(io_lib:format("rolled back: ~b of ~b ramped runs failed", [F, C + F])),
        rolled_back => (maps:with([build, percent, completed, failed, started_at_unix_ms], R))#{
            rolled_back_at_unix_ms => Now}};
%% Too low an average score among the ramp's runs (rollback `score`).
judge(Setting, #{rollback := #{score := #{min_scores := Min, below := Below}}, scores := #{count := C, sum := S}} = R)
        when C >= Min, S < Below * C ->
    Now = loom_clock:now_ms(),
    Setting#{ramp => null, revision => maps:get(revision, Setting) + 1, changed_at_unix_ms => Now,
        actor_id => <<"loom">>,
        reason => iolist_to_binary(io_lib:format("rolled back: average ~s score ~.3f of ~b ramped runs is below ~p",
            [maps:get(name, maps:get(score, maps:get(rollback, R))), S / C, C, Below])),
        rolled_back => (maps:with([build, percent, completed, failed, scores, started_at_unix_ms], R))#{
            rolled_back_at_unix_ms => Now}};
judge(Setting, R) -> Setting#{ramp => R}.

%% The build a worker needs to claim this queued remote attempt (`none`: any).
%% `Current` is the scope's current build, read once per discovery or claim.
required(#execution{result = R}, Current) ->
    case maps:get(worker_build, R, null) of
        null when Current =:= null -> none;
        null -> Current;
        Build -> Build
    end.

change(Options, Context, Command) ->
    case loom_authorization:check(Options, manage_worker_build, Context, (resource(Options, Context))#{command => Command}) of
        ok ->
            Store = loom_services:store(Options),
            Key = {worker_build_command, maps:get(scope, Context), maps:get(command_id, Command)},
            {ok, Digest} = loom_protocol:digest(set_worker_build, Command), Actor = actor(Context),
            loom_store:transaction(Store, fun() ->
                case loom_store:get(Store, capacity_controls, Key) of
                    {ok, #capacity_control{data = #{version := 1, actor_id := Actor, digest := Digest, receipt := Receipt}}} ->
                        {ok, Receipt};
                    {ok, #capacity_control{data = #{version := 1, actor_id := Other}}} when Other =/= Actor ->
                        loom_workflow:error_result(forbidden);
                    {ok, _} -> loom_workflow:error_result(idempotency_conflict);
                    {error, not_found} -> commit(Store, Options, Context, Command, Key, Digest)
                end
            end);
        Error -> Error
    end.

commit(Store, Options, Context, Command, Key, Digest) ->
    Scope = maps:get(scope, Context),
    #{revision := Revision, current := Previous} = Current = setting(Store, Scope),
    Now = loom_clock:now_ms(),
    case {maps:get(expected_revision, Command), Revision < ?MAX, ramp(Current, Command, Revision + 1, Now)} of
        {_, _, {error, Code}} -> loom_workflow:error_result(Code);
        {Revision, true, {ok, Ramp}} ->
            Next = Current#{revision => Revision + 1, current => maps:get(current, Command), ramp => Ramp,
                reason => maps:get(reason, Command), actor_id => actor(Context), changed_at_unix_ms => Now},
            Receipt = #{schema_version => 1, command_id => maps:get(command_id, Command),
                instance_id => maps:get(instance_id, Options), scope => Scope, actor_id => actor(Context),
                expected_revision => Revision, revision => Revision + 1, previous => Previous,
                current => maps:get(current, Command), ramp => public_ramp(Ramp),
                reason => maps:get(reason, Command), accepted_at_unix_ms => Now},
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {worker_build, Scope}, data = Next}),
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key,
                data = #{version => 1, actor_id => actor(Context), digest => Digest, receipt => Receipt}}),
            {ok, Receipt};
        {Revision, false, _} -> loom_workflow:error_result(worker_build_revision_exhausted);
        _ -> loom_workflow:error_result(stale_revision)
    end.

%% The ramp after a change. A command without `ramp` keeps the running one,
%% unless it makes the ramp's build current (a promotion, which ends it); `null`
%% ends it; a new ramp starts counting from zero. Changing only the percent of
%% the same build keeps its counts.
ramp(#{ramp := Old}, Command, Revision, Now) ->
    Current = maps:get(current, Command),
    case maps:find(ramp, Command) of
        error ->
            case Old of
                #{build := Current} -> {ok, null};
                _ -> {ok, Old}
            end;
        {ok, null} -> {ok, null};
        {ok, #{build := Current}} -> {error, ramp_is_current};
        {ok, #{build := Build, percent := Percent} = New} ->
            Rollback = case maps:get(rollback, New, null) of
                null -> null;
                Rule -> maps:with([min_runs, max_failure_percent, score], Rule)
            end,
            %% Failures are judged with both min_runs and max_failure_percent; a
            %% rule needs that, a score part, or both.
            Failures = [K || K <- [min_runs, max_failure_percent], is_map(Rollback), maps:is_key(K, Rollback)],
            case Rollback =:= null orelse (length(Failures) =/= 1 andalso
                    (length(Failures) =:= 2 orelse maps:is_key(score, Rollback))) of
                false -> {error, invalid_rollback};
                true -> ramp_with(Old, Build, Percent, Rollback, Revision, Now)
            end
    end.

ramp_with(Old, Build, Percent, Rollback, Revision, Now) ->
    case Old of
        #{build := Build} = Same ->
            {ok, Same#{percent => Percent, rollback => Rollback}};
        _ ->
            {ok, #{id => Revision, build => Build, percent => Percent, rollback => Rollback,
                started_at_unix_ms => Now, completed => 0, failed => 0}}
    end.

public_ramp(null) -> null;
public_ramp(R) -> maps:with([build, percent, rollback, started_at_unix_ms, completed, failed, scores], R).

setting(Store, Scope) ->
    Base = #{version => 1, revision => 0, current => null, ramp => null, rolled_back => null, reason => null,
        actor_id => null, changed_at_unix_ms => null},
    case loom_store:get(Store, capacity_controls, {worker_build, Scope}) of
        {ok, #capacity_control{data = #{version := 1} = S}} -> maps:merge(Base, S);
        _ -> Base
    end.

projection(Options, Context, S) ->
    (maps:with([revision, current, rolled_back, reason, actor_id, changed_at_unix_ms], S))#{schema_version => 1,
        ramp => public_ramp(maps:get(ramp, S)),
        instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context)}.

resource(Options, Context) -> #{instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context)}.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
