%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Steps waiting for room under the instance's limits of outstanding operations
%% (`capacity => #{when_full => wait}`; otherwise such a step is refused).
%%
%% A step that finds no room records that it waits (loom_scheduler) and is listed
%% here, in memory: after a restart every ready step asks again. Whenever an attempt
%% ends, and every second, the first steps in order are told to ask again, as many as
%% there is room for. Higher priority goes first, then the older run, so runs that
%% have begun finish before new ones begin. Admission itself stays a transaction of
%% the scheduler: this process only decides who asks next.
%%
%% A run that another run waits for may exceed `remote.max_outstanding`, up to the
%% engine's own bound. Its caller can hold a place while it waits: if callers held
%% every place, none of them would ever end.
-module(loom_admission_queue).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([new/1, start_link/1, room/5, wait/4, freed/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(KINDS, [nested, local, remote]).
-define(RECHECK_MS, 1000).
%% Between two looks at the room, when many attempts end at once.
-define(PAUSE_MS, 20).

%% The queue of one instance, as its processes' options carry it.
new(Registry) -> {{loom_service, Registry, ?MODULE}, atomics:new(length(?KINDS), [])}.
start_link(Options) -> gen_server:start_link(?MODULE, Options, []).

%% In the admission's transaction: `ok`, or why this step waits. `Asked` is true for a
%% step told to ask again; any other goes behind those already waiting.
room(Options, P, Registration, Asked, Store) ->
    case maps:get(when_full, Options, refuse) of
        refuse -> ok;
        wait ->
            {_, Sizes} = maps:get(admission_queue, Options),
            case loom_remote:admit(Options, Registration, P,
                    loom_operation_capacity:admit(Store, loom_outstanding_control:limit(Options))) of
                #{reserved := false} = Admission -> {wait, maps:get(reason, Admission, outstanding_limit_reached)};
                _ -> case Asked orelse atomics:get(Sizes, index(kind(P, Registration))) =:= 0 of
                    true -> ok;
                    false -> {wait, others_waiting}
                end
            end
    end.

%% The calling scheduler's step waits: it is sent {room, TaskId} when it may ask again.
wait(Options, P, T, Registration) ->
    W = loom_workflow:metadata(P),
    #{since_unix_ms := Since} = maps:get(T#task.id, maps:get(capacity_waits, W)),
    Key = {rank(T#task.priority), maps:get(created_at, W), Since, T#task.id},
    {Server, _} = maps:get(admission_queue, Options),
    gen_server:cast(loom_services:resolve(Server), {wait, kind(P, Registration), Key, self()}).

%% An attempt ended.
freed(#{when_full := wait, admission_queue := {Server, Sizes}}) ->
    case lists:any(fun(K) -> atomics:get(Sizes, index(K)) > 0 end, ?KINDS) of
        %% Only a hint: without the queue (the instance stops), nothing waits.
        true -> try gen_server:cast(loom_services:resolve(Server), freed) catch exit:_ -> ok end;
        false -> ok
    end;
freed(_) -> ok.

rank(critical) -> 0; rank(high) -> 1; rank(low) -> 3; rank(_) -> 2.
index(nested) -> 1; index(local) -> 2; index(remote) -> 3.
kind(P, Registration) ->
    case {maps:get(dispatch, Registration, execute), loom_remote:nested(P)} of
        {remote, true} -> nested;
        {remote, false} -> remote;
        _ -> local
    end.

init(Options) ->
    {_, Sizes} = maps:get(admission_queue, Options),
    [atomics:put(Sizes, index(K), 0) || K <- ?KINDS],
    {ok, #{options => Options, sizes => Sizes, timer => none, warned => false,
        waiting => #{K => gb_trees:empty() || K <- ?KINDS}}}.
handle_call(_, _, S) -> {reply, {error, unknown_call}, S}.
handle_cast({wait, Kind, Key, Pid}, #{waiting := Waiting} = S) ->
    Tree = gb_trees:enter(Key, Pid, maps:get(Kind, Waiting)),
    {noreply, arm(?PAUSE_MS, warned(Kind, sized(Kind, Tree, S)))};
handle_cast(freed, S) -> {noreply, arm(?PAUSE_MS, S)};
handle_cast(_, S) -> {noreply, S}.
handle_info({timeout, Ref, look}, #{timer := {Ref, _}} = S) -> {noreply, look(S#{timer => none})};
handle_info(_, S) -> {noreply, S}.

%% One timer, at the earlier of the times asked for.
arm(Ms, #{timer := none} = S) ->
    S#{timer => {erlang:start_timer(Ms, self(), look), erlang:monotonic_time(millisecond) + Ms}};
arm(Ms, #{timer := {Ref, At}} = S) ->
    case erlang:monotonic_time(millisecond) + Ms < At of
        true -> _ = erlang:cancel_timer(Ref), arm(Ms, S#{timer => none});
        false -> S
    end.

look(#{waiting := Waiting} = S) ->
    case lists:all(fun gb_trees:is_empty/1, maps:values(Waiting)) of
        true -> S#{warned => false};
        false ->
            %% A database that does not answer now is asked again: steps keep waiting.
            {Next, Told} = try tell(?KINDS, places(maps:get(options, S)), S, 0)
                catch _:_ -> {S, 0} end,
            %% One that was told may no longer want its place (its run was cancelled).
            arm(case Told of 0 -> ?RECHECK_MS; _ -> 5 * ?PAUSE_MS end, Next)
    end.
places(Options) ->
    Store = loom_services:store(Options),
    loom_store:read_transaction(Store, fun() ->
        All = case loom_outstanding_control:limit(Options) of
            infinity -> 1000000;
            Limit -> Limit - loom_store:held_count(Store)
        end,
        Held = loom_store:remote_held_count(Store),
        #{all => All, remote => loom_remote:max_outstanding(Options, false) - Held,
            nested => loom_remote:max_outstanding(Options, true) - Held}
    end).
tell([], _, S, Told) -> {S, Told};
tell([Kind | Rest], #{all := All} = Places, #{waiting := Waiting} = S, Told) ->
    {Left, Count} = first(maps:get(Kind, Waiting), min(All, maps:get(Kind, Places, All)), 0),
    Taken = maps:map(fun(local, N) -> N; (K, N) when K =:= all; Kind =/= local -> N - Count; (_, N) -> N end, Places),
    tell(Rest, Taken, sized(Kind, Left, S), Told + Count).
first(Tree, Places, Count) ->
    case Count >= Places orelse gb_trees:is_empty(Tree) of
        true -> {Tree, Count};
        false ->
            {Key, Pid, Left} = gb_trees:take_smallest(Tree),
            case is_process_alive(Pid) of
                true -> Pid ! {room, element(4, Key)}, first(Left, Places, Count + 1);
                false -> first(Left, Places, Count)
            end
    end.
sized(Kind, Tree, #{sizes := Sizes, waiting := Waiting} = S) ->
    atomics:put(Sizes, index(Kind), gb_trees:size(Tree)),
    S#{waiting => Waiting#{Kind => Tree}}.
warned(_, #{warned := true} = S) -> S;
warned(Kind, #{options := O} = S) ->
    logger:notice("loom: instance ~ts has as many outstanding operations as its limits allow; further ~ts steps wait "
        "for one to end", [maps:get(instance_id, O, <<"?">>), case Kind of local -> "local"; _ -> "worker" end]),
    S#{warned => true}.
