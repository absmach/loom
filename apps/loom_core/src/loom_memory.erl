%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Keyed durable state ("agent memory"): JSON values that outlive runs, kept per
%% scope in named stores and addressed by key, for example a user's preferences or
%% what an agent learned about a customer.
%%
%% Journaled code reads, lists and writes them through journal entries
%% (loom_journal kinds `memory_get`, `memory_list`, `memory_put` and
%% `memory_delete`), applied in the same commit that records the entry: a later
%% attempt of the step gets the recorded value or write result back, so a read
%% never changes under replay and a write happens once. Hosts and operators use
%% the same keys with `read_memory` / `write_memory` authority.
%%
%% Every write takes the store's next revision, so a revision is never reused,
%% even after a delete. `expected_revision` makes a write conditional: 0 means the
%% key must not exist, N that its current revision is N. In journaled code a
%% failed condition is a result (`written: false` with the current revision),
%% which code can act on deterministically; through the API it is
%% `stale_revision`. Values are bounded like journal values (64 KiB of JSON) and
%% a store holds at most 100,000 keys per scope.
%%
%% A write may set `ttl_ms`: the key then reads as absent once its deadline
%% passes, and the notification service's sweep (sweep/1) deletes it. A write
%% without `ttl_ms` keeps the key until it is deleted. Keys are listed by prefix
%% in key (byte) order with a cursor. Values live in the store's memory_entries
%% table; key <<>> of each store holds its revision counter and key count.
-module(loom_memory).
-compile({no_auto_import, [size/1]}).
-include_lib("loom_store/include/loom_store.hrl").
-export([read/4, write/8, remove/6, page/7, sweep/1, sweep_batch/0, forget/2, get/3, put/3, delete/3, list/3]).

-define(MAX_KEYS, 100000).
-define(MAX_REVISION, 9007199254740991).
-define(MAX_VALUE_BYTES, 65536).
-define(API_PAGE_BYTES, 1048576).
-define(SWEEP_BATCH, 500).

%% #{value, revision, updated_at_unix_ms, updated_by, expires_at_unix_ms} or
%% none; an expired key is none.
read(Store, Scope, Name, Key) ->
    case raw(Store, Scope, Name, Key) of
        none -> none;
        D -> case live(D, loom_clock:now_ms()) of true -> D; false -> none end
    end.

raw(Store, Scope, Name, Key) ->
    case loom_store:get(Store, memory_entries, {Scope, Name, Key}) of
        {ok, #memory_entry{data = #{version := 1} = D}} -> D;
        _ -> none
    end.

live(#{expires_at_unix_ms := X}, Now) when is_integer(X) -> X > Now;
live(_, _) -> true.

%% Inside the caller's transaction. `Ttl` is null or milliseconds. {ok, Revision}
%% or {conflict, Current} (0: absent) or {error, memory_store_full}.
write(Store, Scope, Name, Key, Value, Expected, By, Ttl) ->
    Stored = raw(Store, Scope, Name, Key),
    Now = loom_clock:now_ms(),
    Old = case Stored =/= none andalso live(Stored, Now) of true -> Stored; false -> none end,
    case matches(Old, Expected) of
        false -> {conflict, revision(Old)};
        true ->
            #{next := Next, keys := Keys} = Seq = seq(Store, Scope, Name),
            Count = case Stored of none -> Keys + 1; _ -> Keys end,
            case Count =< ?MAX_KEYS andalso Next =< ?MAX_REVISION of
                false -> {error, memory_store_full};
                true ->
                    Expires = case Ttl of null -> null; Ms -> Now + Ms end,
                    ok = loom_store:put(Store, memory_entries, #memory_entry{id = {Scope, Name, Key},
                        data = #{version => 1, value => Value, revision => Next, updated_at_unix_ms => Now,
                            updated_by => By, expires_at_unix_ms => Expires}}),
                    ok = put_seq(Store, Scope, Name, Seq#{next => Next + 1, keys => Count}),
                    {ok, Next}
            end
    end.

%% Inside the caller's transaction. {ok, Deleted} or {conflict, Current}.
remove(Store, Scope, Name, Key, Expected, _By) ->
    Stored = raw(Store, Scope, Name, Key),
    Old = case Stored =/= none andalso live(Stored, loom_clock:now_ms()) of true -> Stored; false -> none end,
    case matches(Old, Expected) of
        false -> {conflict, revision(Old)};
        true ->
            case Stored of
                none -> ok;
                _ -> drop(Store, Scope, Name, Key)
            end,
            {ok, Old =/= none}
    end.

drop(Store, Scope, Name, Key) ->
    ok = loom_store:delete(Store, memory_entries, {Scope, Name, Key}),
    #{keys := Keys} = Seq = seq(Store, Scope, Name),
    ok = put_seq(Store, Scope, Name, Seq#{keys => max(Keys - 1, 0)}).

matches(_, null) -> true;
matches(Old, Expected) -> revision(Old) =:= Expected.

revision(none) -> 0;
revision(#{revision := R}) -> R.

seq(Store, Scope, Name) ->
    case loom_store:get(Store, memory_entries, {Scope, Name, <<>>}) of
        {ok, #memory_entry{data = #{version := 1} = S}} -> S;
        _ -> #{version => 1, next => 1, keys => 0}
    end.

put_seq(Store, Scope, Name, S) ->
    loom_store:put(Store, memory_entries, #memory_entry{id = {Scope, Name, <<>>}, data = S}).

%% Up to `Limit` live keys of a store after `After` that start with `Prefix`, in
%% key order, with their values, stopping before `MaxBytes` of JSON. Returns
%% {Entries, Next}: Next is the cursor to continue from, or null at the end. A
%% value that does not fit even a page of its own is left out of its entry
%% (`value_omitted`), so that the listing still names every key; `full` when not
%% even that fits. The store leaves out expired keys: skipped here, they would
%% use up the rows read and end the listing early.
page(Store, Scope, Name, Prefix, After, Limit, MaxBytes) ->
    take(loom_store:memory_page(Store, Scope, Name, Prefix, After, Limit + 1, loom_clock:now_ms()),
        Limit, MaxBytes, []).

take([], _, _, Acc) -> {lists:reverse(Acc), null};
take(_, 0, _, [Last | _] = Acc) -> {lists:reverse(Acc), maps:get(<<"key">>, Last)};
take([#memory_entry{id = {_, _, Key}, data = D} | Rest], Left, Budget, Acc) ->
    Entry = entry(Key, D),
    Omitted = Entry#{<<"value">> => null, <<"value_omitted">> => true},
    case {size(Entry) =< Budget, Acc} of
        {true, _} -> take(Rest, Left - 1, Budget - size(Entry), [Entry | Acc]);
        {false, [Last | _]} -> {lists:reverse(Acc), maps:get(<<"key">>, Last)};
        {false, []} ->
            case size(Omitted) =< Budget of
                true -> take(Rest, Left - 1, Budget - size(Omitted), [Omitted]);
                false -> full
            end
    end.

%% With the comma after it.
size(Entry) -> iolist_size(json:encode(Entry)) + 1.

entry(Key, D) ->
    #{<<"key">> => Key, <<"value">> => maps:get(value, D), <<"revision">> => maps:get(revision, D),
      <<"updated_at_unix_ms">> => maps:get(updated_at_unix_ms, D),
      <<"expires_at_unix_ms">> => maps:get(expires_at_unix_ms, D, null)}.

%% Delete a batch of the keys whose deadline passed; returns how many. The batch was
%% full when that is sweep_batch/0: more may be due.
sweep_batch() -> ?SWEEP_BATCH.
sweep(Options) ->
    Store = loom_services:store(Options),
    Due = loom_store:memory_expired(Store, loom_clock:now_ms(), ?SWEEP_BATCH),
    length([ok || #memory_entry{id = {Scope, Name, Key}} <- Due,
        loom_store:transaction(Store, fun() ->
            case raw(Store, Scope, Name, Key) of
                none -> false;
                D -> case live(D, loom_clock:now_ms()) of
                    true -> false;
                    false -> drop(Store, Scope, Name, Key), true
                end
            end
        end)]).

%% Every store of a scope, when the scope expires (loom_retirement).
forget(Store, Scope) -> loom_store:memory_forget(Store, Scope).

%% One key of the caller's scope (`read_memory`): absent keys answer
%% `revision: 0` and `value: null`.
get(Instance, Context, Query) ->
    read_call(Instance, Context, Query, memory_query, fun(Store, Scope, #{store := Name, key := Key}) ->
        {ok, projection(Name, Key, read(Store, Scope, Name, Key))}
    end).

%% Keys of one store of the caller's scope (`read_memory`), with values: those
%% starting with `prefix`, after the `after` cursor, at most `limit` (100) and
%% about 1 MiB of values per page; `next` continues the listing (null: done).
list(Instance, Context, Query) ->
    read_call(Instance, Context, Query, memory_list, fun(Store, Scope, #{store := Name} = Q) ->
        {Entries, Next} = page(Store, Scope, Name, maps:get(prefix, Q, <<>>), maps:get('after', Q, <<>>),
            maps:get(limit, Q, 100), ?API_PAGE_BYTES),
        {ok, #{schema_version => 1, store => Name, entries => Entries, next => Next}}
    end).

read_call(Instance, Context, Query, Schema, Read) ->
    case loom_workflow:boundary(Schema, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, read_memory, Context, resource(Options, Context, Query)) of
                    ok -> Read(loom_services:store(Options), maps:get(scope, Context), Query);
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% Write one key of the caller's scope (`write_memory`), optionally for `ttl_ms`.
put(Instance, Context, Command) ->
    case sized(maps:get(value, Command, null)) of
        ok -> change(Instance, Context, Command, put_memory, put_fun(Command));
        Error -> Error
    end.

put_fun(Command) ->
    fun(Store, Scope, Name, Key, Expected, By) ->
        case write(Store, Scope, Name, Key, maps:get(value, Command), Expected, By, maps:get(ttl_ms, Command, null)) of
            {ok, Revision} -> {ok, #{schema_version => 1, store => Name, key => Key, written => true, revision => Revision}};
            {conflict, _} -> loom_workflow:error_result(stale_revision);
            {error, Code} -> loom_workflow:error_result(Code)
        end
    end.

%% Values are bounded like journal values.
sized(Value) ->
    try iolist_size(json:encode(Value)) of
        N when N =< ?MAX_VALUE_BYTES -> ok;
        _ -> loom_workflow:error_result(memory_value_too_large)
    catch _:_ -> ok
    end.

%% Delete one key of the caller's scope (`write_memory`).
delete(Instance, Context, Command) ->
    change(Instance, Context, Command, delete_memory, fun(Store, Scope, Name, Key, Expected, By) ->
        case remove(Store, Scope, Name, Key, Expected, By) of
            {ok, Deleted} -> {ok, #{schema_version => 1, store => Name, key => Key, deleted => Deleted}};
            {conflict, _} -> loom_workflow:error_result(stale_revision)
        end
    end).

change(Instance, Context, Command, Schema, Apply) ->
    case loom_workflow:boundary(Schema, Context, Command) of
        ok ->
            loom_api:command(fun() ->
                Options = loom_instance:options(Instance),
                #{store := Name, key := Key} = Command,
                case loom_authorization:check(Options, write_memory, Context, resource(Options, Context, Command)) of
                    ok ->
                        Store = loom_services:store(Options),
                        By = #{actor_id => maps:get(id, maps:get(actor, Context))},
                        loom_store:transaction(Store, fun() ->
                            Apply(Store, maps:get(scope, Context), Name, Key,
                                maps:get(expected_revision, Command, null), By)
                        end);
                    Error -> Error
                end
            end);
        Error -> Error
    end.

projection(Name, Key, none) ->
    #{schema_version => 1, store => Name, key => Key, value => null, revision => 0,
        updated_at_unix_ms => null, updated_by => null, expires_at_unix_ms => null};
projection(Name, Key, D) ->
    (maps:with([value, revision, updated_at_unix_ms, updated_by], D))#{schema_version => 1, store => Name,
        key => Key, expires_at_unix_ms => maps:get(expires_at_unix_ms, D, null)}.

resource(Options, Context, Request) ->
    (maps:with([store, key, prefix], Request))#{instance_id => maps:get(instance_id, Options),
        scope => maps:get(scope, Context)}.
