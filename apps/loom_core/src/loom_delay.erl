%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Delayed submissions. A run submitted with `start_at_unix_ms` (absolute) or
%% `delay_ms` (from its creation) is stored `held` with a `delay` hold and
%% starts nothing. The hold's start time is the run's next due time, which the
%% store indexes (PostgreSQL `next_due_at_ms`), so the instance owner finds due
%% runs in order, after a restart too, without scanning.
%%
%% When it is due the run goes through admission as if submitted then: a paused
%% definition holds it (or refuses it, in `reject` mode), flow control queues
%% it by its key, otherwise it starts. Its deadline counts from that start, and
%% a `ttl_ms` counts from the start time. A delayed run can be cancelled.
-module(loom_delay).
-include_lib("loom_store/include/loom_store.hrl").
-export([wrap/3, release_due/2, cancel_held/3, start_at/1]).

-define(PER_PASS, 64).

%% Hold the run when its start lies ahead; otherwise admit it now.
wrap(Options, Command, Start) ->
    case maps:is_key(start_at_unix_ms, Command) orelse maps:is_key(delay_ms, Command) of
        false -> Start;
        true -> fun(Project) ->
            W = loom_workflow:metadata(Project), Created = maps:get(created_at, W),
            At = case maps:find(start_at_unix_ms, Command) of
                {ok, Absolute} -> Absolute;
                error -> Created + maps:get(delay_ms, Command)
            end,
            case At > Created of
                true -> hold(Options, Project, At);
                false -> Start(Project)
            end
        end
    end.

hold(Options, Project, At) ->
    Store = loom_services:store(Options), Id = Project#project.id,
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, projects, Id) of
            {ok, _} -> {error, {already_started, Id}};
            {error, not_found} ->
                W = loom_workflow:metadata(Project),
                %% The start time stays on the run after its hold changes.
                Held = Project#project{status = held, planning_context = #{workflow => W#{
                    start_at_unix_ms => At, hold => #{status => held, kind => delay, start_at_unix_ms => At,
                    held_at_unix_ms => maps:get(created_at, W)}}}},
                _ = loom_workflow:save(Held, #{}, Options, workflow_submitted,
                    #{<<"held">> => true, <<"start_at_unix_ms">> => At}),
                {ok, #{schema_version => 1, workflow_id => Id}}
        end
    end).

%% The start time of a run still waiting for it, or null.
start_at(#project{status = held, planning_context = #{workflow := #{hold :=
        #{kind := delay, status := held, start_at_unix_ms := At}}}}) -> At;
start_at(_) -> null.

%% Called by the instance owner every pass: release the runs now due.
release_due(Registry, Options) ->
    Store = loom_services:store(Options),
    Due = loom_store:due_runs(Store, held, loom_clock:now_ms(), ?PER_PASS),
    %% A concurrent cancel wins: the next pass sees the current run.
    lists:foreach(fun(P) ->
        try release(Registry, Options, P#project.id)
        catch error:stale_revision -> ok; error:{transaction_aborted, {stale_revision, _}} -> ok end
    end, Due).

release(Registry, Options, Id) ->
    Store = loom_services:store(Options),
    case loom_store:get(Store, projects, Id) of
        {ok, P} ->
            case start_at(P) of
                null -> ok;
                _ -> admit(Registry, Options, P)
            end;
        _ -> ok
    end.

%% Admission at the start time: definition pause, then flow control, then start.
admit(Registry, Options, P) ->
    W = loom_workflow:metadata(P), Now = loom_clock:now_ms(),
    Context = maps:get(context, W), Name = maps:get(name, maps:get(definition, W)),
    Due = P#project{planning_context = #{workflow => W#{hold => (maps:get(hold, W))#{
        status => released, released_at_unix_ms => Now}}}},
    case loom_definition_pause:admission(Options, Context, Name) of
        reject ->
            DW = loom_workflow:metadata(Due),
            _ = loom_workflow:save(Due#project{status = cancelled}, maps:get(statuses, DW), Options,
                workflow_cancelled, #{<<"reason">> => <<"definition_paused">>}),
            ok;
        hold ->
            case loom_definition_pause:hold(Options, Context, Name, Due) of
                run -> start(Registry, Options, Due);
                _ -> ok
            end;
        run -> start(Registry, Options, Due)
    end.

start(Registry, Options, P) ->
    case loom_flow:adopt(Options, P) of
        adopted -> loom_flow:kick(Options);
        no_flow ->
            W = loom_workflow:metadata(P), Now = loom_clock:now_ms(),
            Limit = maps:get(max_duration_ms, maps:get(limits, maps:get(definition, W))),
            Active = P#project{status = active, planning_context = #{workflow => W#{deadline => Now + Limit,
                hold => (maps:get(hold, W))#{started => false}}}},
            Saved = loom_workflow:save(Active, maps:get(statuses, W), Options, workflow_released, #{}),
            Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
            _ = loom_project_sup_sup:start_project(Manager, Saved, [], Options),
            ok
    end.

%% Cancel command on a delayed run: nothing has started.
cancel_held(Prepared, Options, Audit) ->
    W = loom_workflow:metadata(Prepared),
    {ok, loom_workflow:save(Prepared#project{status = cancelled}, maps:get(statuses, W), Options,
        workflow_cancelled, Audit)}.
