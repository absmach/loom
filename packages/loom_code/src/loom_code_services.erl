%% Internal dependency helpers. References resolve current children
%% through an ETS table owned by that supervisor. Lookup never calls a parent
%% synchronously during child initialization or shutdown.
-module(loom_code_services).
-export([start_child/4]).
-export([capacity_call/3, context_call/3, publish/4]).
-export([store/1, context/1, notifications/1, resolve/1, available/1]).

store(Options) -> maps:get(store, Options, default).
context(Options) -> maps:get(context_server, Options, loom_context).
notifications(Options) -> maps:get(notification_server, Options, loom_code_notification_service).

start_child(Table, Name, Module, Args) ->
    case apply(Module, start_link, Args) of
        {ok, Pid} = Result -> true = ets:insert(Table, {Name, Pid}), Result;
        Error -> Error
    end.

resolve({loom_service, Table, Name}) ->
    try ets:lookup(Table, Name) of
        [{Name, Pid}] when is_pid(Pid) -> Pid;
        _ -> exit({service_unavailable, Name})
    catch error:badarg -> exit({service_unavailable, Name}) end;
resolve(Server) -> Server.

available(Server) ->
    try resolve(Server) of
        Pid when is_pid(Pid) -> is_process_alive(Pid);
        Name when is_atom(Name) -> whereis(Name) =/= undefined
    catch exit:_ -> false end.

%% Legacy test adapters implement module callbacks. Explicit instances use the
%% same capacity implementation through a current service reference.
capacity_call(Module, Method, Args) when is_atom(Module) -> apply(Module, Method, Args);
capacity_call(Server, Method, Args) ->
    Bounded = case {Method, Args} of
        {release, [Ref]} -> [Ref, 5000];
        {cancel, [Ref]} -> [Ref, 5000];
        _ -> Args
    end,
    apply(loom_code_capacity_manager, Method, [resolve(Server) | Bounded]).

context_call(Options, Method, Args) ->
    case maps:find(context_server, Options) of
        error -> apply(loom_context, Method, Args);
        {ok, Server} -> apply(loom_context, Method, [Server | Args])
    end.

publish(Options, Type, ProjectId, TaskId) ->
    case maps:find(notification_server, Options) of
        error -> loom_code_notification_service:publish(Type, ProjectId, TaskId);
        {ok, Server} -> loom_code_notification_service:publish(Server, Type, ProjectId, TaskId)
    end.
