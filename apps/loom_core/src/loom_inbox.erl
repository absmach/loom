%% Run inbox: ordered, durable messages sent to a running run, for agent sessions
%% and other long-running steps that take input while they work (a chat turn, a
%% steering instruction, a correction). Unlike a signal, a message is accepted
%% whether or not the run waits for it: it queues until a journaled step receives
%% it, in send order, once.
%%
%% A step receives with a journaled `receive` entry: it either takes the next
%% message at once, waits for one (without holding a worker), or with a zero
%% timeout returns nothing when none is queued. The received message is the
%% entry's recorded result, so replay returns the same message. The first step that
%% receives owns the run's inbox; other steps of the run cannot receive.
%%
%% A run accepts at most 1,000 messages of at most 64 KiB of JSON each; continue
%% as new for longer sessions. A message ID repeated with the same value returns
%% the original sequence.
-module(loom_inbox).
-include_lib("loom_store/include/loom_store.hrl").
-export([send/3, signal_name/0, begin_receive/2, take/3, resolve_waiting/3, resolve_waiting/4]).

-define(SIGNAL, <<"loom:message">>).
-define(MAX_MESSAGES, 1000).
-define(MAX_BYTES, 65536).

signal_name() -> ?SIGNAL.

send(Instance, Context, Command) ->
    loom_api:command(fun() -> send_call(Instance, Context, Command) end).

send_call(Instance, Context, Command) ->
    case loom_workflow:boundary(message, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance),
            #{workflow_id := W, message_id := MsgId, value := Value} = Command,
            case loom_workflow:lookup(Options, Context, W) of
                {ok, P} ->
                    Schema = maps:get(message_schema, maps:get(definition, loom_workflow:metadata(P)), null),
                    case {loom_authorization:check(Options, signal, Context, #{workflow_id => W}),
                          Schema =:= null orelse loom_input_schema:check(Schema, Value) =:= ok} of
                        {ok, true} -> append(Instance, Options, W, MsgId, Value);
                        {ok, false} -> loom_workflow:error_result(message_schema_mismatch);
                        {Error, _} -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

append(Instance, Options, W, MsgId, Value) ->
    Encoded = iolist_to_binary(json:encode(Value)),
    Digest = crypto:hash(sha256, Encoded),
    Store = loom_services:store(Options),
    Reply = case byte_size(Encoded) =< ?MAX_BYTES of
        false -> loom_workflow:error_result(output_limit_exceeded);
        true ->
            loom_store:transaction(Store, fun() ->
                {ok, P} = loom_store:get(Store, projects, W),
                Inbox = #{next := Last, ids := Ids} = inbox(Store, W),
                case {maps:find(MsgId, Ids), loom_workflow:terminal(P#project.status)} of
                    {{ok, {Seq, Digest}}, _} -> {ok, Seq};
                    {{ok, _}, _} -> loom_workflow:error_result(idempotency_conflict);
                    {error, true} -> loom_workflow:error_result(workflow_not_active);
                    {error, false} when Last >= ?MAX_MESSAGES -> loom_workflow:error_result(inbox_full);
                    {error, false} ->
                        Seq = Last + 1,
                        ok = put(Store, {inbox_message, W, Seq}, #{version => 1, message_id => MsgId,
                            value => Value, sent_at_unix_ms => loom_clock:now_ms()}),
                        ok = put(Store, {inbox, W}, Inbox#{next => Seq, ids => Ids#{MsgId => {Seq, Digest}}}),
                        {ok, Seq}
                end
            end)
    end,
    case Reply of
        {ok, Sequence} ->
            %% After the commit: a step that paused before it is woken here; one
            %% that pauses after it finds the message when it pauses.
            wake(Instance, Store, W, Sequence, 3),
            {ok, #{schema_version => 1, workflow_id => W, message_id => MsgId, sequence => Sequence}};
        Error -> Error
    end.

%% Signal the owning step if it waits for a message. Any refusal (not waiting yet,
%% already resumed, run finished) leaves the message queued for its next receive.
wake(Instance, Store, W, Sequence, Tries) ->
    case {cursor(Store, W), loom_store:get(Store, projects, W)} of
        {#{task_id := T}, {ok, P}} when T =/= null ->
            case loom_store:get(Store, tasks, T) of
                {ok, #task{status = waiting_signal, title = Step}} ->
                    Meta = loom_workflow:metadata(P),
                    Command = #{schema_version => 1, workflow_id => W, step_id => Step, signal_name => ?SIGNAL,
                        value => null, expected_revision => maps:get(revision, Meta),
                        command_id => <<"msg-", (binary:encode_hex(crypto:hash(sha256,
                            term_to_binary({W, Sequence, Tries})), lowercase))/binary>>},
                    case loom_control:signal(Instance, maps:get(context, Meta), Command) of
                        {error, #{code := stale_revision}} when Tries > 1 -> wake(Instance, Store, W, Sequence, Tries - 1);
                        _ -> ok
                    end;
                _ -> ok
            end;
        _ -> ok
    end.

%% Inside the journal begin transaction of a `receive` entry. Returns the next
%% message (and claims the inbox for this step), `empty`, or `in_use`.
begin_receive(Store, #{workflow_id := W, task_id := T}) ->
    case take(Store, W, T) of
        {ok, Message, Cursor} -> ok = write(Store, Cursor), {message, Message};
        {none, Cursor} -> ok = write(Store, Cursor), empty;
        in_use -> in_use
    end.

%% The next unreceived message for step `T`, with the cursor record that marks it
%% received; the caller writes both in one commit.
take(Store, W, T) ->
    case cursor(Store, W) of
        #{task_id := Owner} when Owner =/= null, Owner =/= T -> in_use;
        #{consumed := Consumed} = C ->
            Claimed = cursor_record(W, C#{task_id => T}),
            case loom_store:get(Store, capacity_controls, {inbox_message, W, Consumed + 1}) of
                {ok, #capacity_control{data = M}} ->
                    {ok, message(Consumed + 1, M), cursor_record(W, C#{task_id => T, consumed => Consumed + 1})};
                _ -> {none, Claimed}
            end
    end.

%% Complete a step's pending wait. A message wait takes the next message instead
%% of the delivered value; returns the entry and any extra records to write.
resolve_waiting(Store, T, Value) -> resolve_waiting(Store, T, Value, none).

%% `Name` is the delivery that resolves it (a signal, the inbox's or an event's
%% name): a wait_any takes the branch that accepts it and records {name, value}.
resolve_waiting(Store, T = #task{project_id = W, id = Id}, Value, Name) ->
    case loom_journal:waiting_entry(Store, T) of
        #journal_entry{data = #{any := _} = E} ->
            case loom_journal:any_branch_for(E, Name) of
                #{kind := message, name := Branch} ->
                    case take(Store, W, Id) of
                        {ok, Message, Cursor} ->
                            {ok, Entry} = loom_journal:resolve_waiting(Store, T,
                                #{<<"name">> => Branch, <<"value">> => Message}, #{wait_outcome => signalled}),
                            {ok, Entry, [{capacity_controls, Cursor}]};
                        _ -> none
                    end;
                #{name := Branch} ->
                    {ok, Entry} = loom_journal:resolve_waiting(Store, T,
                        #{<<"name">> => Branch, <<"value">> => Value}, #{wait_outcome => signalled}),
                    {ok, Entry, []};
                none -> none
            end;
        #journal_entry{data = #{signal_name := ?SIGNAL}} ->
            case take(Store, W, Id) of
                {ok, Message, Cursor} ->
                    {ok, Entry} = loom_journal:resolve_waiting(Store, T, Message, #{wait_outcome => signalled}),
                    {ok, Entry, [{capacity_controls, Cursor}]};
                _ -> none
            end;
        none -> none;
        _ ->
            case loom_journal:resolve_waiting(Store, T, Value, #{wait_outcome => signalled}) of
                {ok, Entry} -> {ok, Entry, []};
                none -> none
            end
    end.

message(Seq, #{message_id := MsgId, value := Value, sent_at_unix_ms := At}) ->
    #{<<"message_id">> => MsgId, <<"sequence">> => Seq, <<"value">> => Value, <<"sent_at_unix_ms">> => At}.

inbox(Store, W) ->
    case loom_store:get(Store, capacity_controls, {inbox, W}) of
        {ok, #capacity_control{data = D}} -> D;
        _ -> #{version => 1, next => 0, ids => #{}}
    end.

cursor(Store, W) ->
    case loom_store:get(Store, capacity_controls, {inbox_cursor, W}) of
        {ok, #capacity_control{data = D}} -> D;
        _ -> #{version => 1, consumed => 0, task_id => null}
    end.

cursor_record(W, Data) -> #capacity_control{id = {inbox_cursor, W}, data = Data}.
write(Store, Record) -> loom_store:put(Store, capacity_controls, Record).
put(Store, Id, Data) -> write(Store, #capacity_control{id = Id, data = Data}).
