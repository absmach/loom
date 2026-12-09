%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_capacity_manager).

-behaviour(gen_server).

-include_lib("loom_store/include/loom_store.hrl").

-export([
    start_link/0,
    start_link/1,
    request/5,
    release/1,
    release/2,
    cancel/1,
    cancel/2,
    report_cost/2,
    set_limit/1,
    status/0
]).
-export([start_link/2, request/6, release/3, cancel/3, report_cost/3, set_limit/2, status/1]).
-export([observe/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    store = default,
    control_options = undefined,
    control = undefined,
    max_workers = 4,
    active = #{},
    queues = #{},
    rotation = [],
    costs = #{},
    global_budget = infinity,
    project_budgets = #{},
    %% Writes the history notes (log_event/3), so no call waits on the store.
    notes = undefined
}).

start_link() ->
    start_link(application:get_env(loom_core, capacity, #{})).

start_link(Options) ->
    start_link(?MODULE, Options).

%% Explicit service references allow independent host-owned instances.
start_link(unregistered, Options) ->
    gen_server:start_link(?MODULE, Options, []);
start_link(Name, Options) when is_atom(Name) ->
    gen_server:start_link({local, Name}, ?MODULE, Options, []).

request(ProjectId, TaskId, Requester, Priority, Owner) ->
    request(?MODULE, ProjectId, TaskId, Requester, Priority, Owner).

request(Server, ProjectId, TaskId, Requester, Priority, Owner) ->
    gen_server:call(Server, {request, ProjectId, TaskId, Requester, Priority, Owner}).

release(Ref) ->
    release(Ref, 5000).

%% Bounded-timeout variants for a caller that must not block on this
%% service's default 5-second gen_server:call timeout -- notably a
%% coordinator's own terminate/2, where an unresponsive capacity manager
%% (however unlikely in practice) must not stall the whole supervision
%% tree's shutdown. Safe to bound tightly: a request/5 owner is monitored,
%% so a lease is released anyway once its owning process actually exits,
%% regardless of whether this explicit call succeeds.
release(Ref, Timeout) ->
    release(?MODULE, Ref, Timeout).

release(Server, Ref, Timeout) ->
    gen_server:call(Server, {release, Ref}, Timeout).

cancel(Ref) ->
    cancel(Ref, 5000).

cancel(Ref, Timeout) ->
    cancel(?MODULE, Ref, Timeout).

cancel(Server, Ref, Timeout) ->
    gen_server:call(Server, {cancel, Ref}, Timeout).

report_cost(ProjectId, Amount) ->
    report_cost(?MODULE, ProjectId, Amount).

report_cost(Server, ProjectId, Amount) ->
    gen_server:call(Server, {report_cost, ProjectId, Amount}).

set_limit(MaxWorkers) ->
    set_limit(?MODULE, MaxWorkers).

set_limit(Server, MaxWorkers) ->
    gen_server:call(Server, {set_limit, MaxWorkers}).

status() ->
    status(?MODULE).

status(Server) ->
    gen_server:call(Server, status).

%% Internal projection: callers supply only freshly authorized workflow/task
%% bindings. Never return process IDs, lease references, costs or hidden work.
observe(Server, Tasks) -> gen_server:call(Server, {observe, Tasks}, 250).

init(Options) ->
    Store = maps:get(store, Options, default),
    Control = case maps:is_key(instance_id, Options) of
        true ->
            case loom_capacity_control:initialize(Options) of
                {ok, Setting} ->
                    case loom_outstanding_control:initialize(Options) of
                        {ok, _} -> case loom_budget_control:initialize(Options) of
                            {ok, _} -> Setting;
                            {error, BudgetReason} -> error(BudgetReason)
                        end;
                        {error, OutstandingReason} -> error(OutstandingReason)
                    end;
                {error, Reason} -> error(Reason)
            end;
        false -> undefined
    end,
    {ok, #state{
        store = Store,
        notes = notes_writer(Store),
        control_options = Options,
        control = Control,
        max_workers = case Control of undefined -> maps:get(max_workers, Options, 4); _ -> maps:get(max_workers, Control) end,
        global_budget = maps:get(global_budget, Options, infinity),
        project_budgets = maps:get(project_budgets, Options, #{}),
        %% This service lives outside every project's one_for_all subtree, so
        %% a same-node project restart never touches it -- but it still has
        %% no durable backing of its own, so a full node restart (the
        %% scenario the durable store backend supports) would otherwise
        %% reset every project's spend to 0, silently granting a fresh
        %% budget on top of whatever was already reported. Reconstructing
        %% from the cost ledger closes that gap; for a fresh (ETS-backed or
        %% newly-provisioned) store the ledger is empty and this is `#{}`,
        %% same as before.
        costs = reconcile_costs(Store)
    }}.

reconcile_costs(Store) ->
    loom_store:fold_costs(Store, fun(#cost_ledger_entry{data = #{project_id := ProjectId, amount := Amount}}, Acc) ->
        maps:update_with(ProjectId, fun(Existing) -> Existing + Amount end, Amount, Acc)
    end, #{}).

handle_call({Type, Context, Value}, _From, State = #state{control = Control, control_options = Options})
        when Control =/= undefined, (Type =:= set_capacity orelse Type =:= capacity_query orelse Type =:= capacity_result) ->
    Result = case loom_workflow:boundary(Type, Context, Value) of
        ok -> case Type of
            set_capacity -> loom_capacity_control:change(Options, Context, Value, Control);
            capacity_query -> loom_capacity_control:query(Options, Context, Control);
            capacity_result -> loom_capacity_control:result(Options, Context, Value)
        end;
        Error -> Error
    end,
    case Result of
        {ok, Receipt, replay} -> {reply, {ok, Receipt}, State};
        {ok, Receipt, Next} ->
            Updated = State#state{control = Next, max_workers = maps:get(max_workers, Next)},
            {reply, {ok, Receipt}, dispatch_all(Updated)};
        _ -> {reply, Result, State}
    end;
handle_call({Type, Context, Value}, _From, State = #state{control = Control, control_options = Options})
        when Control =/= undefined, (Type =:= set_outstanding_capacity orelse
            Type =:= outstanding_capacity_query orelse Type =:= outstanding_capacity_result) ->
    Result = case loom_workflow:boundary(Type, Context, Value) of
        ok -> case Type of
            set_outstanding_capacity -> loom_outstanding_control:change(Options, Context, Value);
            outstanding_capacity_query -> loom_outstanding_control:query(Options, Context);
            outstanding_capacity_result -> loom_outstanding_control:result(Options, Context, Value)
        end;
        Error -> Error
    end,
    {reply, Result, State};
handle_call({Type, Context, Value}, _From, State = #state{control = Control, control_options = Options})
        when Control =/= undefined, (Type =:= set_budget orelse Type =:= budget_query orelse Type =:= budget_result) ->
    Result = case loom_workflow:boundary(Type, Context, Value) of
        ok -> case Type of
            set_budget -> loom_budget_control:change(Options, Context, Value);
            budget_query -> loom_budget_control:query(Options, Context);
            budget_result -> loom_budget_control:result(Options, Context, Value)
        end;
        Error -> Error
    end,
    {reply, Result, State};
handle_call({request, ProjectId, TaskId, Requester, Priority, Owner}, _From, State) ->
    case budget_available(ProjectId, State) of
        false ->
            {reply, {denied, budget_exhausted}, State};
        true ->
            Ref = make_ref(),
            Request = #{
                ref => Ref,
                project_id => ProjectId,
                task_id => TaskId,
                requester => Requester,
                priority => Priority,
                owner => Owner,
                monitor => monitor(process, Owner)
            },
            case map_size(State#state.active) < State#state.max_workers of
                true ->
                    State1 = grant(Request, State),
                    {reply, {granted, Ref}, State1};
                false ->
                    State1 = enqueue(Request, State),
                    log_event(State#state.notes, Request, capacity_queued),
                    {reply, {queued, Ref}, State1}
            end
    end;
handle_call({release, Ref}, _From, State) ->
    case maps:take(Ref, State#state.active) of
        error ->
            {reply, {error, not_found}, State};
        {Request, Active1} ->
            demonitor_request(Request),
            State1 = dispatch(State#state{active = Active1}),
            {reply, ok, State1}
    end;
handle_call({cancel, Ref}, _From, State) ->
    {Found, State1} = cancel_queued(Ref, State),
    Reply = case Found of true -> ok; false -> {error, not_found} end,
    {reply, Reply, State1};
handle_call({report_cost, ProjectId, Amount}, _From, State) when is_number(Amount), Amount >= 0 ->
    Current = maps:get(ProjectId, State#state.costs, 0),
    Costs1 = maps:put(ProjectId, Current + Amount, State#state.costs),
    ok = record_cost(State#state.store, ProjectId, Amount),
    {reply, ok, State#state{costs = Costs1}};
handle_call({set_limit, _}, _From, State = #state{control = Control}) when Control =/= undefined ->
    {reply, {error, use_control_api}, State};
handle_call({set_limit, MaxWorkers}, _From, State) when is_integer(MaxWorkers), MaxWorkers >= 0, MaxWorkers =< 1024 ->
    State1 = dispatch_all(State#state{max_workers = MaxWorkers}),
    {reply, ok, State1};
handle_call({observe, Tasks}, _From, State) when map_size(Tasks) =< 10000 ->
    Reply = try
        Active = count_visible(maps:values(State#state.active), Tasks, 1024, #{}),
        Projects = lists:usort([P || {P, _} <- maps:keys(Tasks)]),
        {_, Queued} = lists:foldl(fun(P, {Budget, Counts}) ->
            count_queue(maps:get(P, State#state.queues, []), Tasks, Budget, Counts)
        end, {10000, #{}}, Projects),
        #{status => available, as_of_unix_ms => loom_clock:now_ms(),
            max_workers => State#state.max_workers, active => Active, queued => Queued}
    catch throw:query_limit_exceeded -> #{status => query_limit_exceeded} end,
    {reply, Reply, State};
handle_call(status, _From, State) ->
    Reply = #{
        max_workers => State#state.max_workers,
        active => State#state.active,
        queued => lists:sum([length(Q) || Q <- maps:values(State#state.queues)]),
        costs => State#state.costs,
        global_budget => State#state.global_budget,
        project_budgets => State#state.project_budgets
    },
    {reply, Reply, State};
handle_call(_Message, _From, State) ->
    {reply, {error, unknown_call}, State}.

count_visible(Requests, Tasks, Budget, Counts) ->
    {_, Result} = count_queue(Requests, Tasks, Budget, Counts), Result.
count_queue([], _, Budget, Counts) -> {Budget, Counts};
count_queue([_ | _], _, 0, _) -> throw(query_limit_exceeded);
count_queue([#{project_id := P, task_id := T} | Rest], Tasks, Budget, Counts) ->
    Next = case maps:find({P, T}, Tasks) of
        {ok, Operation} -> maps:update_with(Operation, fun(N) -> N + 1 end, 1, Counts);
        error -> Counts
    end,
    count_queue(Rest, Tasks, Budget - 1, Next).

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info({'DOWN', Monitor, process, Owner, _Reason}, State) ->
    Requests = maps:values(State#state.active) ++ lists:append(maps:values(State#state.queues)),
    Owned = [R || R <- Requests, maps:get(owner, R) =:= Owner],
    case lists:any(fun(R) -> maps:get(monitor, R) =:= Monitor end, Owned) of
        false -> {noreply, State};
        true ->
            Refs = [maps:get(ref, R) || R <- Owned],
            %% Remove every queued lease for the dead owner before releasing
            %% active slots, so dispatch cannot grant its other queued work.
            Cleaned = lists:foldl(fun(Ref, S) -> {_, Next} = cancel_queued(Ref, S), Next end, State, Refs),
            {noreply, lists:foldl(fun release_without_reply/2, Cleaned, Refs)}
    end;
handle_info(_Message, State) ->
    {noreply, State}.

grant(Request = #{ref := Ref}, State) ->
    log_event(State#state.notes, Request, capacity_granted),
    State#state{active = maps:put(Ref, Request, State#state.active)}.

enqueue(Request = #{project_id := ProjectId}, State) ->
    Existing = maps:get(ProjectId, State#state.queues, []),
    Queue1 = insert_by_priority(Request, Existing),
    Rotation1 = case Existing of [] -> State#state.rotation ++ [ProjectId]; _ -> State#state.rotation end,
    State#state{queues = maps:put(ProjectId, Queue1, State#state.queues), rotation = Rotation1}.

insert_by_priority(Request, Queue) ->
    {Before, After} = lists:splitwith(
        fun(Queued) -> priority_rank(maps:get(priority, Queued)) >= priority_rank(maps:get(priority, Request)) end,
        Queue
    ),
    Before ++ [Request | After].

priority_rank(critical) -> 3;
priority_rank(high) -> 2;
priority_rank(normal) -> 1;
priority_rank(low) -> 0;
priority_rank(_) -> 1.

%% Shrinking a limit (including pause) drains existing leases. Releases and
%% owner death must not grant another lease until below the new ceiling.
dispatch(State) when map_size(State#state.active) >= State#state.max_workers ->
    State;
dispatch(State = #state{rotation = []}) ->
    State;
dispatch(State = #state{rotation = [ProjectId | Rest], queues = Queues}) ->
    [Request | Remaining] = maps:get(ProjectId, Queues),
    Queues1 = case Remaining of
        [] -> maps:remove(ProjectId, Queues);
        _ -> maps:put(ProjectId, Remaining, Queues)
    end,
    Rotation1 = case Remaining of [] -> Rest; _ -> Rest ++ [ProjectId] end,
    Next = State#state{queues = Queues1, rotation = Rotation1},
    case budget_available(ProjectId, Next) of
        true ->
            maps:get(owner, Request) ! {capacity_granted, maps:get(ref, Request), maps:get(task_id, Request)},
            grant(Request, Next);
        false ->
            demonitor_request(Request),
            maps:get(owner, Request) ! {capacity_denied, maps:get(ref, Request), maps:get(task_id, Request), budget_exhausted},
            dispatch(Next)
    end.

dispatch_all(State) when map_size(State#state.active) >= State#state.max_workers ->
    State;
dispatch_all(State = #state{rotation = []}) ->
    State;
dispatch_all(State) ->
    dispatch_all(dispatch(State)).

release_without_reply(Ref, State) ->
    case maps:take(Ref, State#state.active) of
        error -> State;
        {Request, Active1} -> demonitor_request(Request), dispatch(State#state{active = Active1})
    end.

demonitor_request(#{monitor := Monitor}) ->
    _ = erlang:demonitor(Monitor, [flush]),
    ok;
demonitor_request(_) ->
    ok.

cancel_queued(Ref, State) ->
    {Found, Queues1} = maps:fold(
        fun(ProjectId, Queue, {Found0, Acc}) ->
            lists:foreach(fun demonitor_request/1, [R || R <- Queue, maps:get(ref, R) =:= Ref]),
            Filtered = [Request || Request <- Queue, maps:get(ref, Request) =/= Ref],
            Removed = length(Filtered) =/= length(Queue),
            Acc1 = case Filtered of [] -> Acc; _ -> maps:put(ProjectId, Filtered, Acc) end,
            {Found0 orelse Removed, Acc1}
        end,
        {false, #{}},
        State#state.queues
    ),
    Rotation1 = [ProjectId || ProjectId <- State#state.rotation, maps:is_key(ProjectId, Queues1)],
    {Found, State#state{queues = Queues1, rotation = Rotation1}}.

budget_available(ProjectId, State) ->
    Total = lists:sum(maps:values(State#state.costs)),
    ProjectCost = maps:get(ProjectId, State#state.costs, 0),
    below(Total, State#state.global_budget) andalso
        below(ProjectCost, maps:get(ProjectId, State#state.project_budgets, infinity)).

below(_Cost, infinity) -> true;
below(Cost, Budget) -> Cost < Budget.

%% A history note only. Every step's admission goes through this service, so
%% it never waits on the store for one: an overloaded store would hold each
%% call past its callers' timeout, crashing their runs' schedulers (and
%% suspending the runs on restart). The notes are written in order by their
%% own process; one the store sheds is skipped, and the admission stands.
log_event(Notes, Request, Type) ->
    Notes ! {note, Request, Type, loom_clock:now_ms() div 1000},
    ok.

%% Linked: a store failure it does not skip stops this service, as it did when
%% the notes were written here. It also ends with this service, however it stops.
notes_writer(Store) ->
    Manager = self(),
    spawn_link(fun() -> notes(Store, monitor(process, Manager)) end).

notes(Store, Manager) ->
    receive
        {note, Request, Type, At} ->
            loom_api:background(fun() -> log_event_now(Store, Request, Type, At) end, ok),
            notes(Store, Manager);
        {'DOWN', Manager, process, _, _} -> ok
    end.

log_event_now(Store, Request, Type, At) ->
    _ = loom_store:append_event(Store, #event{
        id = loom_store:next_event_id(Store),
        project_id = maps:get(project_id, Request),
        task_id = maps:get(task_id, Request),
        type = Type,
        payload = #{requester => maps:get(requester, Request)},
        at = At
    }),
    ok.

record_cost(Store, ProjectId, Amount) ->
    ok = loom_store:put(Store, cost_ledger, #cost_ledger_entry{
        id = loom_store:next_id(Store, "cost"),
        data = #{project_id => ProjectId, amount => Amount, at => (loom_clock:now_ms() div 1000)}
    }).
