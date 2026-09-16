-module(loom_code_notification_service).

-behaviour(gen_server).

-include("loom_code_store.hrl").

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
    gen_server:cast(loom_code_services:resolve(Server), {publish, Type, ProjectId, TaskId}).

status() -> status(?MODULE).
status(Server) ->
    gen_server:call(loom_code_services:resolve(Server), status).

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
    Store = loom_code_services:store(maps:get(options, State)),
    case loom_code_store:get(Store, projects, ProjectId) of
        {ok, Project} ->
            Notification = build_notification(Store, Type, Project, TaskId),
            ok = loom_code_store:put(Store, notifications, Notification),
            invoke_adapter(Notification, State);
        {error, Reason} ->
            log_event(Store, ProjectId, TaskId, notification_failed, #{reason => {project_lookup_failed, Reason}}),
            increment(failed, State)
    end.

invoke_adapter(Notification, State) ->
    Options = maps:get(options, State),
    Adapter = maps:get(adapter, Options, loom_code_notification_adapter_log),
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
    Store = loom_code_services:store(maps:get(options, State)),
    Delivered = Notification#notification{status = delivered, delivery = Delivery},
    ok = loom_code_store:put(Store, notifications, Delivered),
    log_event(Store,
        Delivered#notification.project_id,
        Delivered#notification.task_id,
        notification_sent,
        #{notification_id => Delivered#notification.id, type => Delivered#notification.type}
    ),
    increment(delivered, State);
finish_delivery(Notification, {error, Reason}, State) ->
    Store = loom_code_services:store(maps:get(options, State)),
    Failed = Notification#notification{status = failed, delivery = #{reason => Reason}},
    ok = loom_code_store:put(Store, notifications, Failed),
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
        id = loom_code_store:next_id(Store, "notification"),
        project_id = Project#project.id,
        task_id = TaskId,
        type = Type,
        recipient = Project#project.requested_by,
        content = report(Store, Project, At),
        at = At
    }.

report(Store, Project, At) ->
    ProjectId = Project#project.id,
    Tasks = lists:sort(fun(A, B) -> A#task.id =< B#task.id end,
        loom_code_store:list_by(Store, tasks, fun(Task) -> Task#task.project_id =:= ProjectId end)),
    Merges = lists:sort(fun(A, B) -> A#merge.at =< B#merge.at end,
        loom_code_store:list_by(Store, merges, fun(Merge) ->
            Merge#merge.project_id =:= ProjectId andalso Merge#merge.status =:= completed
        end)),
    Events = loom_code_store:list_events(Store, ProjectId),
    #{
        objective_summary => objective_summary(Project#project.objective_document),
        objective_acceptance => Project#project.acceptance,
        merged_branches => [merge_summary(Merge) || Merge <- Merges],
        tasks => [task_summary(Task) || Task <- Tasks],
        cost_and_time => cost_and_time(Project, At),
        escalations => escalation_summaries(Events, Tasks)
    }.

objective_summary(#objective_document{objective = Objective}) -> Objective;
objective_summary(#{objective := Objective}) -> Objective;
objective_summary(#{<<"objective">> := Objective}) -> Objective;
objective_summary(Objective) when is_binary(Objective) -> Objective;
objective_summary(_) -> undefined.

merge_summary(Merge) ->
    #{
        task_id => Merge#merge.task_id,
        source_branch => Merge#merge.source_branch,
        target_branch => Merge#merge.target_branch,
        commit_sha => Merge#merge.commit_sha
    }.

task_summary(Task) ->
    #{
        id => Task#task.id,
        title => Task#task.title,
        status => Task#task.status,
        execution_history => Task#task.execution_history,
        validation_history => Task#task.validation_history,
        review_history => Task#task.review_history
    }.

cost_and_time(Project, At) ->
    CreatedAt = Project#project.created_at,
    Elapsed = case CreatedAt of
        Started when is_integer(Started) -> max(0, At - Started);
        _ -> undefined
    end,
    #{elapsed_seconds => Elapsed, cost => #{status => not_recorded, total => 0}}.

escalation_summaries(Events, Tasks) ->
    Statuses = maps:from_list([{Task#task.id, Task#task.status} || Task <- Tasks]),
    [#{
        task_id => Event#event.task_id,
        at => Event#event.at,
        status => maps:get(Event#event.task_id, Statuses, unknown),
        resolved => maps:get(Event#event.task_id, Statuses, unknown) =/= escalated_for_human_review
    } || Event <- Events, Event#event.type =:= escalated_for_human_review].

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
    loom_code_store:append_event(Store, #event{
        id = loom_code_store:next_event_id(Store),
        project_id = ProjectId,
        task_id = TaskId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    }).
