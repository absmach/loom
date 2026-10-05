-module(loom_notification_service).

-behaviour(gen_server).

-include_lib("loom_store/include/loom_store.hrl").

-export([start_link/0, start_link/1, publish/3, status/0]).
-export([start_link/2, publish/4, status/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() ->
    start_link(#{}).

start_link(Options) ->
    start_link(?MODULE, Options).

start_link(unregistered, Options) -> gen_server:start_link(?MODULE, Options, []);
start_link(Name, Options) when is_atom(Name) -> gen_server:start_link({local, Name}, ?MODULE, Options, []).

%% Publishers remain usable before the top-level supervisor starts the
%% service. The immutable domain event is still persisted by its owner.
publish(Type, ProjectId, TaskId) ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid, {publish, Type, ProjectId, TaskId})
    end.

publish(Server, Type, ProjectId, TaskId) ->
    gen_server:cast(loom_services:resolve(Server), {publish, Type, ProjectId, TaskId}).

status() -> status(?MODULE).
status(Server) ->
    gen_server:call(loom_services:resolve(Server), status).

init(Options) ->
    {ok, #{options => Options, delivered => 0, failed => 0}}.

handle_call(status, _From, State) ->
    {reply, maps:without([options], State), State};
handle_call(_Message, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast({publish, Type, ProjectId, TaskId}, State) ->
    {noreply, deliver(Type, ProjectId, TaskId, State)};
handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(_Message, State) ->
    {noreply, State}.

deliver(Type, ProjectId, TaskId, State) ->
    Store = loom_services:store(maps:get(options, State)),
    Prepared=loom_store:transaction(Store,fun()->
        case loom_store:get(Store,projects,ProjectId) of
            {ok,#project{planning_context=#{workflow:=#{archive_digest:=_}}}}->skip;
            {ok,Project}->
                Notification=build_notification(Store,Type,Project,TaskId),
                ok=loom_store:put(Store,notifications,Notification),{ok,Notification};
            _->skip
        end
    end),
    case Prepared of {ok,Notification}->invoke_adapter(Notification,State);skip->State end.

invoke_adapter(Notification, State) ->
    Options = maps:get(options, State),
    Adapter = maps:get(adapter, Options, loom_notification_adapter_log),
    AdapterOptions = maps:get(adapter_options, Options, #{}),
    Package = notification_package(Notification),
    Result = try Adapter:notify(Package, AdapterOptions) of
        ok -> {ok, #{}};
        {ok, Delivery} when is_map(Delivery) -> {ok, Delivery};
        {error, Reason} -> {error, Reason};
        Other -> {error, {invalid_adapter_result, Other}}
    catch
        Class:Reason:Stacktrace -> {error, {adapter_crashed, Class, Reason, Stacktrace}}
    end,
    finish_delivery(Notification, Result, State).

finish_delivery(Notification, {ok, Delivery}, State) ->
    Store = loom_services:store(maps:get(options, State)),
    Delivered = Notification#notification{status = delivered, delivery = Delivery},
    ok = loom_store:put(Store, notifications, Delivered),
    log_event(Store,
        Delivered#notification.project_id,
        Delivered#notification.task_id,
        notification_sent,
        #{notification_id => Delivered#notification.id, type => Delivered#notification.type}
    ),
    increment(delivered, State);
finish_delivery(Notification, {error, Reason}, State) ->
    Store = loom_services:store(maps:get(options, State)),
    Failed = Notification#notification{status = failed, delivery = #{reason => Reason}},
    ok = loom_store:put(Store, notifications, Failed),
    log_event(Store,
        Failed#notification.project_id,
        Failed#notification.task_id,
        notification_failed,
        #{notification_id => Failed#notification.id, type => Failed#notification.type, reason => Reason}
    ),
    increment(failed, State).

build_notification(Store, Type, Project, TaskId) ->
    At = erlang:system_time(second),
    #notification{
        id = loom_store:next_id(Store, "notification"),
        project_id = Project#project.id,
        task_id = TaskId,
        type = Type,
        recipient = Project#project.requested_by,
        content = report(Store, Project, At),
        at = At
    }.

report(Store, Project, _At) ->
    #{workflow => loom_workflow:summary(Project),
      tasks => [#{id => T#task.id, title => T#task.title, status => T#task.status}
        || T <- loom_store:workflow_records(Store, tasks, Project#project.id)]}.

notification_package(Notification) ->
    #{
        id => Notification#notification.id,
        project_id => Notification#notification.project_id,
        task_id => Notification#notification.task_id,
        type => Notification#notification.type,
        recipient => Notification#notification.recipient,
        content => Notification#notification.content,
        at => Notification#notification.at
    }.

increment(Key, State) ->
    State#{Key := maps:get(Key, State) + 1}.

log_event(Store, ProjectId, TaskId, Type, Payload) ->
    loom_store:append_event(Store, #event{
        id = loom_store:next_event_id(Store),
        project_id = ProjectId,
        task_id = TaskId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    }).
