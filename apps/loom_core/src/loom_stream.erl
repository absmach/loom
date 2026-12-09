%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable, ordered output stream of one run: progress, partial results or model
%% tokens that applications show while the run works. Entries carry a per-run
%% sequence, so a reader that reconnects resumes exactly after the last entry it
%% saw; nothing published before a reader connects is lost. The stream is
%% evidence of progress, not of the outcome: read the run for its final result.
%%
%% Only the live running attempt of a step may append. A run holds at most
%% 20,000 entries and about 32 MiB; each entry's data is at most 16 KiB.
-module(loom_stream).
-include_lib("loom_store/include/loom_store.hrl").
-export([callback/2, append/3, read/3]).

-define(MAX_ENTRIES, 20000).
-define(MAX_BYTES, 33554432).
-define(MAX_DATA, 16384).
-define(MAX_WAIT_MS, 25000).
-define(POLL_MS, 100).

%% Closure injected into every embedded operation's options.
callback(Options, Envelope) -> fun(Channel, Data) -> append(Options, Envelope, #{channel => Channel, data => Data}) end.

append(Options, #{workflow_id := W, task_id := T, attempt_id := A} = Envelope, #{channel := Channel} = Request) ->
    Data = maps:get(data, Request, null),
    case {valid_channel(Channel), bounded(Data)} of
        {true, {ok, Size}} ->
            Store = loom_services:store(Options),
            loom_store:transaction(Store, fun() ->
                case live(Store, Envelope) of
                    ok ->
                        {Count, Last, Bytes} = loom_store:stream_stats(Store, W),
                        case Count < ?MAX_ENTRIES andalso Bytes + Size =< ?MAX_BYTES of
                            true ->
                                Seq = Last + 1,
                                {ok, P} = loom_store:get(Store, projects, W),
                                Step = step_id(P, T),
                                ok = loom_store:put(Store, stream_entries, #stream_entry{id = {W, Seq}, data = #{
                                    version => 1, sequence => Seq, channel => Channel, data => Data,
                                    step_id => Step, attempt_id => A, at_unix_ms => loom_clock:now_ms()}}),
                                {ok, #{sequence => Seq}};
                            false -> err(stream_limit_reached)
                        end;
                    Error -> Error
                end
            end);
        {false, _} -> err(invalid_request);
        {_, Error} -> Error
    end;
append(_, _, _) -> err(invalid_request).

%% Authorized page of entries after `after`. With `wait_ms`, an empty page waits
%% for new entries until the run finishes or the wait passes (long polling).
read(Instance, Context, #{workflow_id := W} = Query) ->
    Options = loom_instance:options(Instance),
    After = maps:get('after', Query, 0), Limit = min(500, maps:get(limit, Query, 100)),
    Wait = min(?MAX_WAIT_MS, maps:get(wait_ms, Query, 0)),
    case loom_workflow:lookup(Options, Context, W) of
        {ok, _} ->
            case loom_authorization:check(Options, read, Context, #{workflow_id => W}) of
                ok -> poll(Options, W, After, Limit, erlang:monotonic_time(millisecond) + Wait);
                Error -> Error
            end;
        Error -> Error
    end;
read(_, _, _) -> err(invalid_request).

poll(Options, W, After, Limit, Until) ->
    Store = loom_services:store(Options),
    %% Read the status first: an entry appended after this read is still returned
    %% by the page, so `complete` never hides a final entry.
    {ok, P} = loom_store:get(Store, projects, W),
    Rows = loom_store:stream_page(Store, W, After, Limit),
    Finished = finished(P#project.status),
    case Rows =:= [] andalso not Finished andalso erlang:monotonic_time(millisecond) < Until of
        true -> timer:sleep(?POLL_MS), poll(Options, W, After, Limit, Until);
        false ->
            Entries = [maps:with([sequence, channel, data, step_id, attempt_id, at_unix_ms], D) || #stream_entry{data = D} <- Rows],
            Next = case Entries of [] -> After; _ -> maps:get(sequence, lists:last(Entries)) end,
            {ok, #{schema_version => 1, workflow_id => W, entries => Entries, next_after => Next,
                workflow_status => maps:get(status, loom_workflow:summary(P)),
                complete => Finished andalso length(Rows) < Limit}}
    end.

finished(Status) -> lists:member(Status, [completed, failed, cancelled, rejected]).

live(Store, #{workflow_id := W, attempt_id := A, task_id := T}) ->
    case {loom_store:get(Store, executions, A), loom_store:get(Store, projects, W)} of
        {{ok, #execution{project_id = W, task_id = T, status = running}}, {ok, #project{status = active}}} -> ok;
        _ -> err(attempt_not_running)
    end.

step_id(P, TaskId) ->
    W = loom_workflow:metadata(P),
    hd([Id || {Id, Task} <- maps:to_list(maps:get(task_ids, W)), Task =:= TaskId] ++ [null]).

valid_channel(C) -> is_binary(C) andalso byte_size(C) > 0 andalso byte_size(C) =< 64
    andalso unicode:characters_to_binary(C, utf8, utf8) =:= C.

bounded(Value) ->
    case loom_protocol:digest(payload, #{schema_version => 1, value => Value}) of
        {ok, _} ->
            Size = iolist_size(json:encode(Value)),
            case Size =< ?MAX_DATA of true -> {ok, Size}; false -> err(stream_entry_too_large) end;
        _ -> err(invalid_request)
    end.

err(Code) -> loom_workflow:error_result(Code).
