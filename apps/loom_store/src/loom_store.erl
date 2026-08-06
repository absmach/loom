%% Facade over the configured store backend (application env `backend`,
%% default loom_store_ets). Swapping to a Postgres-backed implementation
%% later means implementing loom_store_backend and changing the env value —
%% no caller of this module changes.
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
