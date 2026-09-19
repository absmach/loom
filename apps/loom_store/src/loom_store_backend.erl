-module(loom_store_backend).

-callback init() -> ok.
-callback put(Table :: atom(), Record :: tuple()) -> ok.
-callback get(Table :: atom(), Key :: term()) -> {ok, tuple()} | {error, not_found}.
-callback list(Table :: atom()) -> [tuple()].
-callback delete(Table :: atom(), Key :: term()) -> ok.
-callback append_event(Event :: tuple()) -> ok.
-callback list_events(ProjectId :: term()) -> [tuple()].
-callback next_id(Prefix :: atom() | binary() | string()) -> binary().
-callback next_event_id() -> integer().
-callback capabilities() -> map().
-callback transaction(term(), fun(() -> term())) -> term().

-callback read_transaction(term(), fun(() -> term())) -> term().
