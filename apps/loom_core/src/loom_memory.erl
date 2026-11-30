%% Keyed durable state ("agent memory"): JSON values that outlive runs, kept per
%% scope in named stores and addressed by key, for example a user's preferences or
%% what an agent learned about a customer.
%%
%% Journaled code reads and writes them through journal entries (loom_journal
%% kinds `memory_get`, `memory_put` and `memory_delete`), applied in the same
%% commit that records the entry: a later attempt of the step gets the recorded
%% value or write result back, so a read never changes under replay and a write
%% happens once. Hosts and operators read and write the same keys with
%% `read_memory` / `write_memory` authority.
%%
%% Every write takes the store's next revision, so a revision is never reused,
%% even after a delete. `expected_revision` makes a write conditional: 0 means the
%% key must not exist, N that its current revision is N. In journaled code a
%% failed condition is a result (`written: false` with the current revision),
%% which code can act on deterministically; through the API it is
%% `stale_revision`. Values are bounded like journal values (64 KiB of JSON) and
%% a store holds at most 100,000 keys per scope.
-module(loom_memory).
-include_lib("loom_store/include/loom_store.hrl").
-export([read/4, write/7, remove/6, get/3, put/3, delete/3]).

-define(MAX_KEYS, 100000).
-define(MAX_REVISION, 9007199254740991).
-define(MAX_VALUE_BYTES, 65536).

%% #{value, revision, updated_at_unix_ms, updated_by} or none.
read(Store, Scope, Name, Key) ->
    case loom_store:get(Store, capacity_controls, {memory, Scope, Name, Key}) of
        {ok, #capacity_control{data = #{version := 1} = D}} -> D;
        _ -> none
    end.

%% Inside the caller's transaction. {ok, Revision} or {conflict, Current} (0:
%% absent) or {error, memory_store_full}.
write(Store, Scope, Name, Key, Value, Expected, By) ->
    Old = read(Store, Scope, Name, Key),
    case matches(Old, Expected) of
        false -> {conflict, revision(Old)};
        true ->
            #{next := Next, keys := Keys} = Seq = seq(Store, Scope, Name),
            Count = case Old of none -> Keys + 1; _ -> Keys end,
            case Count =< ?MAX_KEYS andalso Next =< ?MAX_REVISION of
                false -> {error, memory_store_full};
                true ->
                    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {memory, Scope, Name, Key},
                        data = #{version => 1, value => Value, revision => Next,
                            updated_at_unix_ms => loom_clock:now_ms(), updated_by => By}}),
                    ok = put_seq(Store, Scope, Name, Seq#{next => Next + 1, keys => Count}),
                    {ok, Next}
            end
    end.

%% Inside the caller's transaction. {ok, Deleted} or {conflict, Current}.
remove(Store, Scope, Name, Key, Expected, _By) ->
    Old = read(Store, Scope, Name, Key),
    case {matches(Old, Expected), Old} of
        {false, _} -> {conflict, revision(Old)};
        {true, none} -> {ok, false};
        {true, _} ->
            ok = loom_store:delete(Store, capacity_controls, {memory, Scope, Name, Key}),
            #{keys := Keys} = Seq = seq(Store, Scope, Name),
            ok = put_seq(Store, Scope, Name, Seq#{keys => max(Keys - 1, 0)}),
            {ok, true}
    end.

matches(_, null) -> true;
matches(Old, Expected) -> revision(Old) =:= Expected.

revision(none) -> 0;
revision(#{revision := R}) -> R.

seq(Store, Scope, Name) ->
    case loom_store:get(Store, capacity_controls, {memory_seq, Scope, Name}) of
        {ok, #capacity_control{data = #{version := 1} = S}} -> S;
        _ -> #{version => 1, next => 1, keys => 0}
    end.

put_seq(Store, Scope, Name, S) ->
    loom_store:put(Store, capacity_controls, #capacity_control{id = {memory_seq, Scope, Name}, data = S}).

%% One key of the caller's scope (`read_memory`): absent keys answer
%% `revision: 0` and `value: null`.
get(Instance, Context, Query) ->
    case loom_workflow:boundary(memory_query, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                #{store := Name, key := Key} = Query,
                case loom_authorization:check(Options, read_memory, Context, resource(Options, Context, Query)) of
                    ok ->
                        D = read(loom_services:store(Options), maps:get(scope, Context), Name, Key),
                        {ok, projection(Name, Key, D)};
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% Write one key of the caller's scope (`write_memory`).
put(Instance, Context, Command) ->
    case sized(maps:get(value, Command, null)) of
        ok -> change(Instance, Context, Command, put_memory, put_fun(Command));
        Error -> Error
    end.

put_fun(Command) ->
    fun(Store, Scope, Name, Key, Expected, By) ->
        case write(Store, Scope, Name, Key, maps:get(value, Command), Expected, By) of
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
        updated_at_unix_ms => null, updated_by => null};
projection(Name, Key, D) ->
    (maps:with([value, revision, updated_at_unix_ms, updated_by], D))#{schema_version => 1, store => Name, key => Key}.

resource(Options, Context, Request) ->
    #{instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context),
        store => maps:get(store, Request), key => maps:get(key, Request)}.
