%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Rolling retention in an open namespace (the lifecycle action
%% `retention_expire`): deletes finished runs older than the lifecycle policy's
%% `min_age_ms`, children before their parents, at most `limit` (1-8) a call,
%% scanning run IDs after `after_id`.
%%
%% A deleted run is gone: reading it answers not_found, and a repeated submission
%% starts it again. What it cost stays counted: the call's charges go into the
%% accounting history as one row (none when they are zero). A run the archive
%% would refuse (a held reservation, an unknown charge, an unsettled provider call,
%% a live remote session, a pending notification) is left for a later scan. On an
%% instance with an archive, only runs archived and pruned are deleted, so every
%% run is archived first; its archive stays readable. Schedule occurrences keep
%% their deduplication identity.
%%
%% Each call deletes in one transaction and records nothing of its own, so
%% repeating one is harmless: it deletes what is eligible then. An instance with
%% an independent recovery authority is refused (`recovery_configured`): that
%% authority keeps every accepted submission. PostgreSQL only.
-module(loom_retention).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/3]).

-define(SCAN, 64).
-define(FINISHED, [<<"completed">>, <<"failed">>, <<"cancelled">>, <<"rejected">>]).

run(O, _, _) when is_map_key(recovery, O) -> err(recovery_configured);
run(O, C, #{after_id := After, limit := Limit}) ->
    S = loom_services:store(O), Sc = maps:get(scope, C),
    Result = loom_store:authorized_transaction(S, fun() -> ok end,
        fun(_) -> loom_authorization:check(O, lifecycle_admin, C, #{command => #{after_id => After, limit => Limit}}) end,
        fun(_) -> expire(S, Sc, After, Limit, is_map(maps:get(archive, O, undefined))) end),
    case Result of
        {ok, #{workflow_ids := Ids}} ->
            Manager = maps:get(project_manager, O),
            lists:foreach(fun(Id) -> loom_project_sup_sup:stop_project(Manager, Id) end, Ids),
            Result;
        Error -> Error
    end.

expire({loom_store_pg, #{instance := I}} = S, Sc, After, Limit, Archive) ->
    Before = loom_clock:now_ms() - maps:get(min_age_ms, loom_lifecycle:policy(S, Sc)),
    %% Finished long enough ago, with no child left, and a parent (if any) that
    %% qualifies too: a child goes before its parent, never under a live one.
    {ok, _, Rows} = loom_pg_tx:query(S,
        "SELECT w.payload FROM loom.workflows w WHERE w.instance_id=$1 AND w.scope=$2 AND w.workflow_id>$3 "
        "AND w.status=ANY($4::text[]) AND w.finished_at_ms<=$5 "
        "AND NOT EXISTS(SELECT 1 FROM loom.workflows c WHERE c.instance_id=w.instance_id AND c.parent_workflow_id=w.workflow_id) "
        "AND (w.parent_workflow_id IS NULL OR EXISTS(SELECT 1 FROM loom.workflows p WHERE p.instance_id=w.instance_id "
        "AND p.workflow_id=w.parent_workflow_id AND p.status=ANY($4::text[]) AND p.finished_at_ms<=$5)) "
        "ORDER BY w.workflow_id LIMIT $6 FOR UPDATE OF w SKIP LOCKED",
        [I, loom_pg_records:encode(Sc), After, ?FINISHED, Before, ?SCAN]),
    Ps = [loom_pg_collections:hydrate(S, loom_pg_records:decode(B)) || {B} <- Rows],
    Ready = fun(P) -> loom_archive:settled(P, S) andalso (not Archive orelse pruned(S, Sc, P)) end,
    {Gone, Last} = pick(Ready, Ps, Limit, [], null),
    Cost = lists:sum([charge(S, P) || P <- Gone]),
    lists:foreach(fun(P) -> delete(S, Sc, I, P) end, Gone),
    Ids = [P#project.id || P <- Gone],
    case Cost of
        0 -> ok;
        _ -> loom_retirement:history(S, Sc, #{call_id => <<"retention-", (loom_lifecycle:digest(Ids))/binary>>,
                microunits => Cost, tokens => 0, receipt_ref => <<"loom-retention">>}, #{workflow_ids => Ids})
    end,
    %% The scan resumes after the last run looked at; null when this one saw all.
    Next = case length(Rows) < ?SCAN andalso length(Gone) < Limit of
        true -> null;
        false -> Last
    end,
    {ok, #{schema_version => 1, workflow_ids => Ids, microunits => Cost, next_after => Next}};
expire(_, _, _, _, _) -> err(unsupported_profile).

%% Up to Limit runs ready to go, and the last run looked at.
pick(_, [], _, Gone, Last) -> {lists:reverse(Gone), Last};
pick(_, _, 0, Gone, Last) -> {lists:reverse(Gone), Last};
pick(Ready, [P | Rest], Limit, Gone, _) ->
    case Ready(P) of
        true -> pick(Ready, Rest, Limit - 1, [P | Gone], P#project.id);
        false -> pick(Ready, Rest, Limit, Gone, P#project.id)
    end.

pruned(S, Sc, P) ->
    case loom_store_lifecycle:get(S, Sc, archive, P#project.id) of
        #{state := pruned} -> true;
        _ -> false
    end.

%% Known charges; an attempt nothing measured (loom_archive:unmeasured/1) adds none.
charge(S, P) ->
    lists:sum([N || E <- loom_store:workflow_records(S, executions, P#project.id),
        N <- [loom_store_accounting:charge(E)], is_integer(N)]).

delete(S, Sc, I, P) ->
    Id = P#project.id,
    {ok, _, Occurrences} = loom_pg_tx:query(S,
        "SELECT payload FROM loom.schedule_occurrences WHERE instance_id=$1 AND workflow_id=$2", [I, Id]),
    lists:foreach(fun({B}) ->
        R = #schedule_occurrence{data = D} = loom_pg_records:decode(B),
        loom_store:put(S, schedule_occurrences, R#schedule_occurrence{data = D#{workflow_id => null, expired_workflow_id => Id}})
    end, Occurrences),
    lists:foreach(fun(Table) ->
        {Name, _} = loom_pg_records:table(Table),
        {ok, _} = loom_pg_tx:query(S, ["DELETE FROM loom.", Name, " WHERE instance_id=$1 AND workflow_id=$2"], [I, Id])
    end, [stream_entries, journal_entries, usage_calls, activity, notifications, events, cost_ledger, executions, tasks]),
    loom_store:delete(S, projects, Id),
    case loom_store_lifecycle:get(S, Sc, archive, Id) of
        #{} = A -> loom_store_lifecycle:put(S, Sc, archive, Id, A#{state => expired, activated => false});
        none -> ok
    end.

err(Code) -> loom_workflow:error_result(Code).
