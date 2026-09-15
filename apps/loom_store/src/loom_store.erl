%% Legacy calls use the configured backend. New instance-scoped calls use an
%% explicit Mnesia handle; opening one never changes the standalone backend.
-module(loom_store).

-export([
    init/0,
    put/2,
    get/2,
    list/1,
    list_by/2,
    delete/2,
    append_event/1,
    list_events/1,
    next_id/1,
    next_event_id/0
]).
-export([open/1, put/3, get/3, list/2, list_by/3, delete/3,
    append_event/2, list_events/2, next_id/2, next_event_id/1]).
-export_type([handle/0]).

-opaque handle() :: {loom_store_mnesia, binary()} | default.

-spec open(binary()) -> {ok, handle()} | {error, term()}.
open(InstanceId) -> loom_store_mnesia:open(InstanceId).

put(default, Table, Record) -> put(Table, Record);
put(Handle, Table, Record) -> loom_store_mnesia:put(Handle, Table, Record).
get(default, Table, Key) -> get(Table, Key);
get(Handle, Table, Key) -> loom_store_mnesia:get(Handle, Table, Key).
list(default, Table) -> list(Table);
list(Handle, Table) -> loom_store_mnesia:list(Handle, Table).
list_by(Handle, Table, FilterFun) -> lists:filter(FilterFun, list(Handle, Table)).
delete(default, Table, Key) -> delete(Table, Key);
delete(Handle, Table, Key) -> loom_store_mnesia:delete(Handle, Table, Key).
append_event(default, Event) -> append_event(Event);
append_event(Handle, Event) -> loom_store_mnesia:append_event(Handle, Event).
list_events(default, ProjectId) -> list_events(ProjectId);
list_events(Handle, ProjectId) -> loom_store_mnesia:list_events(Handle, ProjectId).
next_id(default, Prefix) -> next_id(Prefix);
next_id(Handle, Prefix) -> loom_store_mnesia:next_id(Handle, Prefix).
next_event_id(default) -> next_event_id();
next_event_id(Handle) -> loom_store_mnesia:next_event_id(Handle).

-spec backend() -> module().
backend() ->
    application:get_env(loom_store, backend, loom_store_ets).

init() -> (backend()):init().

put(Table, Record) -> (backend()):put(Table, Record).

get(Table, Key) -> (backend()):get(Table, Key).

list(Table) -> (backend()):list(Table).

-spec list_by(atom(), fun((tuple()) -> boolean())) -> [tuple()].
list_by(Table, FilterFun) ->
    lists:filter(FilterFun, list(Table)).

delete(Table, Key) -> (backend()):delete(Table, Key).

append_event(Event) -> (backend()):append_event(Event).

list_events(ProjectId) -> (backend()):list_events(ProjectId).

next_id(Prefix) -> (backend()):next_id(Prefix).

next_event_id() -> (backend()):next_event_id().
