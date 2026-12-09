%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% One writer at a time per instance, queued in this VM before it borrows a
%% pooled connection. Writers already run one by one (the instance writer
%% lock); waiting for that lock while holding a connection would leave the
%% pool full of idle writers, and reads would be turned away behind them.
%% A writer that dies, or stops waiting, is skipped.
-module(loom_pg_writer_gate).
-export([start_link/1, enter/2, leave/2]).

start_link(Owner) ->
    {ok, spawn_link(fun() -> loop(monitor(process, Owner), none, queue:new()) end)}.

%% Wait up to Timeout ms for the gate. Stopping early withdraws the request:
%% the gate acknowledges, so a late grant never stays in the caller's mailbox.
enter(Gate, Timeout) ->
    Ref = make_ref(),
    M = monitor(process, Gate),
    Gate ! {enter, self(), Ref},
    receive
        {?MODULE, Ref, entered} -> demonitor(M, [flush]), {ok, Ref};
        {'DOWN', M, process, Gate, _} -> {error, owner_lost}
    after Timeout ->
        Gate ! {cancel, self(), Ref},
        receive
            {?MODULE, Ref, cancelled} -> ok;
            {'DOWN', M, process, Gate, _} -> ok
        end,
        demonitor(M, [flush]),
        receive {?MODULE, Ref, entered} -> ok after 0 -> ok end,
        {error, timeout}
    end.

leave(Gate, Ref) -> Gate ! {leave, Ref}, ok.

loop(Owner, Holder, Queue) ->
    receive
        {'DOWN', Owner, process, _, _} -> ok;
        {enter, Pid, Ref} ->
            Waiter = {Pid, Ref, monitor(process, Pid)},
            case Holder of
                none -> loop(Owner, grant(Waiter), Queue);
                _ -> loop(Owner, Holder, queue:in(Waiter, Queue))
            end;
        {leave, Ref} -> leave(Owner, Holder, Queue, Ref);
        {cancel, Pid, Ref} ->
            Pid ! {?MODULE, Ref, cancelled},
            leave(Owner, Holder, Queue, Ref);
        {'DOWN', M, process, _, _} ->
            case Holder of
                {_, _, M} -> next(Owner, Queue);
                _ -> loop(Owner, Holder, queue:filter(fun({_, _, W}) -> W =/= M end, Queue))
            end
    end.

leave(Owner, {_, Ref, M}, Queue, Ref) ->
    demonitor(M, [flush]),
    next(Owner, Queue);
leave(Owner, Holder, Queue, Ref) ->
    {Gone, Kept} = lists:partition(fun({_, R, _}) -> R =:= Ref end, queue:to_list(Queue)),
    [demonitor(M, [flush]) || {_, _, M} <- Gone],
    loop(Owner, Holder, queue:from_list(Kept)).

next(Owner, Queue) ->
    case queue:out(Queue) of
        {{value, Waiter}, Rest} -> loop(Owner, grant(Waiter), Rest);
        {empty, _} -> loop(Owner, none, Queue)
    end.

grant(Waiter = {Pid, Ref, _}) ->
    Pid ! {?MODULE, Ref, entered},
    Waiter.
