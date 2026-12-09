%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% A synchronous, single-writer stream per attempt. Raw records never enter a
%% service mailbox or the store. Host code is trusted; this is not a BEAM sandbox.
-module(loom_activity).
-include_lib("loom_store/include/loom_store.hrl").
-export([execute/5, invoke/6, page/3]).

-define(RETAINED, 64).
-define(MAX_RECORDS, 1024).
-define(MAX_BYTES, 4096).

execute(Module, Envelope, OperationOptions, Options, Context) ->
    invoke(execute, Module, Envelope, OperationOptions, Options, Context).

invoke(Function, Module, Envelope, OperationOptions, #{activity := undefined}, _) ->
    Module:Function(Envelope, OperationOptions);
invoke(Function, Module, Envelope, OperationOptions, Options, Context) ->
    Owner = self(), Token = make_ref(),
    put(Token, active),
    Emit = fun(Record) ->
        case self() =:= Owner andalso get(Token) =:= active of
            true -> append(Envelope, Record, Options, Context);
            false -> loom_workflow:error_result(forbidden)
        end
    end,
    try Module:Function(Envelope, OperationOptions#{loom_activity => Emit})
    after erase(Token) end.

append(Envelope, Record, Options, Context) ->
    Store = loom_services:store(Options), Id = maps:get(attempt_id, Envelope),
    History = history(Store, Id),
    case maps:get(next_sequence, History) > ?MAX_RECORDS of
        true -> loom_workflow:error_result(capture_limit_reached);
        false ->
            case {valid_record(Record), authorized(Store, Envelope, Options, Context)} of
                {true, true} -> redact_and_store(Envelope, Record, Options, History);
                {false, _} -> loom_workflow:error_result(invalid_activity);
                {_, false} -> loom_workflow:error_result(forbidden)
            end
    end.

authorized(Store, Envelope, Options, Context) ->
    case {loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
          loom_store:get(Store, executions, maps:get(attempt_id, Envelope))} of
        {{ok, #project{status = active}}, {ok, #execution{status = running, result = #{intent := Envelope}}}} ->
            loom_authorization:check(Options, activity_append, Context, Envelope) =:= ok;
        _ -> false
    end.

redact_and_store(Envelope, Record, Options, History) ->
    #{module := Module, options := RedactorOptions} = maps:get(activity, Options),
    Redacted = try Module:redact(Record, RedactorOptions) catch _:_ -> error end,
    case Redacted of
        {ok, Safe} ->
            case valid_record(Safe) of
                true -> save(Envelope, Safe, applied, Options, History);
                false -> loom_workflow:error_result(redaction_failed)
            end;
        drop -> save(Envelope, #{schema_version => 1, kind => event, level => info,
            text => <<"Activity withheld by host redaction policy.">>}, withheld, Options, History);
        _ -> loom_workflow:error_result(redaction_failed)
    end.

valid_record(Record) ->
    case loom_protocol:validate(activity, Record) of
        {ok, _} -> iolist_size(json:encode(Record)) =< ?MAX_BYTES;
        _ -> false
    end.

save(Envelope, Safe, Redaction, Options, _) ->
    Store = loom_services:store(Options),
    Result = loom_store:transaction(Store, fun() ->
        %% Redaction may synchronously report measurements. Refresh the shared
        %% row after that callback so an activity append cannot overwrite them.
        History = history(Store, maps:get(attempt_id, Envelope)),
        Sequence = maps:get(next_sequence, History),
        case Sequence > ?MAX_RECORDS of
            true -> loom_workflow:error_result(capture_limit_reached);
            false ->
                At = loom_clock:now_ms(),
                case loom_spans:record(History, Safe, At) of
                    {ok, WithSpans} ->
                        Event = Safe#{sequence => Sequence, at_unix_ms => At, redaction => Redaction},
                        Entries = lists:sublist([Event | maps:get(entries, History)], ?RETAINED),
                        Next = WithSpans#{entries => Entries, next_sequence => Sequence + 1},
                        ok = loom_store:put(Store, activity, #activity{id = maps:get(attempt_id, Envelope), data = Next}),
                        Receipt = #{schema_version => 1, sequence => Sequence},
                        {ok, case Safe of
                            #{metadata := #{<<"loom_span">> := _}} -> Receipt#{span_recorded => true};
                            _ -> Receipt
                        end};
                    Error -> Error
                end
        end
    end),
    ok = loom_store:sync(Store),
    Result.

history(Store, Id) ->
    case loom_store:get(Store, activity, Id) of
        {ok, #activity{data = Data}} -> Data;
        {error, not_found} -> #{entries => [], next_sequence => 1}
    end.

%% Invoked only after workflow scope/read and execution identity checks.
page(Store, Id, Query) ->
    History = history(Store, Id),
    Last = maps:get(next_sequence, History) - 1,
    First = max(1, Last - ?RETAINED + 1),
    After = maps:get(after_sequence, Query), Limit = maps:get(limit, Query),
    Entries = [E || E <- lists:reverse(maps:get(entries, History)), maps:get(sequence, E) > After],
    Page = lists:sublist(Entries, Limit),
    Cursor = case Page of [] -> After; _ -> maps:get(sequence, lists:last(Page)) end,
    #{schema_version => 1, attempt_id => Id, entries => Page,
        next_cursor => Cursor, first_sequence => First, last_sequence => Last,
        gap => After < First - 1, cursor_ahead => After > Last,
        has_more => length(Entries) > Limit, retained_limit => ?RETAINED,
        capture_limit => ?MAX_RECORDS, capture_limit_reached => Last >= ?MAX_RECORDS}.
