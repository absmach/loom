%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Ephemeral fleet observations. Presence is never execution authority.
%% Monotonic expiry, bounded rows and non-renewing replay keep diagnostics honest.
-module(loom_worker_presence).
-behaviour(gen_server).
-export([start_link/0, request/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-define(TTL, 30000).
-define(RETENTION, 60000).
-define(MAX, 1024).
-define(SCOPE_MAX, 64).

start_link() -> gen_server:start_link(?MODULE, [], []).
init([]) -> {ok, #{}}.

request(Instance, Action, Context, Command) ->
    case valid(Action, Context, Command) of
        false -> loom_workflow:error_result(invalid_request);
        true ->
            O = loom_instance:options(Instance),
            Resource = #{instance_id => maps:get(instance_id, O), scope => maps:get(scope, Context)},
            Policy = case Action of presence -> worker_presence; inventory -> observe_workers end,
            case loom_authorization:check(O, Policy, Context, Resource#{command => Command}) of
                ok ->
                    Pid = loom_instance:service(Instance, ?MODULE),
                    Result = gen_server:call(Pid, {Action, Context, Command}),
                    case loom_authorization:check(O, Policy, Context, Resource#{command => Command}) of
                        ok -> filter(Result, Action, O, Context);
                        Error -> Error
                    end;
                Error -> Error
            end
    end.

filter({ok, #{workers := Rows} = Reply}, inventory, O, C) ->
    Visible = [R || R <- Rows, loom_authorization:check(O, observe_worker, C,
        #{scope => maps:get(scope, C), worker_id => maps:get(worker_id, R)}) =:= ok],
    {ok, Reply#{workers => Visible}};
filter(Result, _, _, _) -> Result.

handle_call({Action, C, Cmd}, _, State) ->
    Now = erlang:monotonic_time(millisecond),
    Live = maps:filter(fun(_, R) -> Now - maps:get(seen, R) < ?RETENTION end, State),
    Scope = maps:get(scope, C),
    case Action of
        presence ->
            Key = {Scope, maps:get(id, maps:get(actor, C))},
            {Reply, Next} = announce(Key, Cmd, Now, Live),
            {reply, Reply, Next};
        inventory ->
            Rows = [project(Id, R, Now) || {{S, Id}, R} <- maps:to_list(Live), S =:= Scope],
            {reply, {ok, #{schema_version => 1, workers => lists:sort(Rows),
                as_of_unix_ms => loom_clock:now_ms(),
                ttl_ms => ?TTL, retention_ms => ?RETENTION,
                scope_limit => ?SCOPE_MAX, instance_limit => ?MAX,
                authority => observation_only}}, Live}
    end.

announce({Scope, _} = Key, Cmd, Now, Rows) ->
    case maps:find(Key, Rows) of
        {ok, #{command := Cmd, reply := Reply}} -> {{ok, Reply}, Rows};
        {ok, #{command := Old, seen := Seen}} ->
            Same = maps:get(session_id, Old) =:= maps:get(session_id, Cmd),
            case {Same, maps:get(sequence, Cmd) > maps:get(sequence, Old), Now - Seen >= ?TTL} of
                {true, true, _} -> save(Key, Cmd, Now, Rows);
                {true, false, _} -> {loom_workflow:error_result(stale_sequence), Rows};
                {false, _, true} -> save(Key, Cmd, Now, Rows);
                _ -> {loom_workflow:error_result(presence_conflict), Rows}
            end;
        error ->
            Count = length([ok || {{S, _}, _} <- maps:to_list(Rows), S =:= Scope]),
            case map_size(Rows) < ?MAX andalso Count < ?SCOPE_MAX of
                true -> save(Key, Cmd, Now, Rows);
                false -> {loom_workflow:error_result(presence_limit_reached), Rows}
            end
    end.

save(Key, Cmd, Now, Rows) ->
    Reply = #{schema_version => 1, session_id => maps:get(session_id, Cmd),
        sequence => maps:get(sequence, Cmd), ttl_ms => ?TTL,
        observed_at_unix_ms => loom_clock:now_ms()},
    {{ok, Reply}, Rows#{Key => #{command => Cmd, seen => Now, reply => Reply}}}.

project(Id, #{command := Cmd, seen := Seen, reply := Reply}, Now) ->
    Fresh = Now - Seen < ?TTL,
    Cmd#{worker_id => Id, freshness => case Fresh of true -> fresh; false -> stale end,
        active => case Fresh of true -> maps:get(active, Cmd); false -> null end,
        observed_at_unix_ms => maps:get(observed_at_unix_ms, Reply)}.

valid(Action, C, Cmd) when is_map(C), is_map(Cmd) ->
    element(1, loom_protocol:validate(context, C)) =:= ok andalso valid_command(Action, Cmd);
valid(_, _, _) -> false.
valid_command(inventory, Cmd) -> map_size(Cmd) =:= 0;
valid_command(presence, #{session_id := Session, sequence := Seq, operations := Ops,
        max_concurrency := Max, active := Active} = Cmd) ->
    map_size(Cmd) =:= 5 andalso id(Session) andalso
    is_integer(Seq) andalso Seq > 0 andalso Seq =< 9007199254740991 andalso
    is_integer(Max) andalso Max >= 1 andalso Max =< 1024 andalso
    is_integer(Active) andalso Active >= 0 andalso Active =< Max andalso
    is_list(Ops) andalso length(Ops) >= 1 andalso length(Ops) =< 32 andalso
    length(lists:usort(Ops)) =:= length(Ops) andalso
    lists:all(fun(#{operation := N, version := V} = Op) ->
        map_size(Op) =:= 2 andalso id(N) andalso id(V); (_) -> false end, Ops);
valid_command(_, _) -> false.
id(V) -> is_binary(V) andalso byte_size(V) > 0 andalso byte_size(V) =< 256
    andalso unicode:characters_to_binary(V, utf8, utf8) =:= V.
handle_cast(_, State) -> {noreply, State}.
handle_info(_, State) -> {noreply, State}.
