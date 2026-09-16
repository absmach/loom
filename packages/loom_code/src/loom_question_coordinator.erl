%% One bounded clarification at a time per project, after the worker releases its slot.
-module(loom_question_coordinator).
-behaviour(gen_server).
-include("loom_code_store.hrl").
-export([start_link/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start_link(Supervisor, Project, Options) ->
    gen_server:start_link(?MODULE, {Supervisor, Project, Options}, []).

init({Supervisor, Project, Options}) ->
    process_flag(trap_exit, true),
    Config = maps:get(question_planner, Options, false),
    case valid_config(Config) of
        true ->
            self() ! bootstrap,
            {ok, #{supervisor => Supervisor, project => Project, options => Options,
                   config => Config, busy => undefined}};
        false -> {stop, invalid_question_planner_configuration}
    end.

handle_call(_, _, State) -> {reply, {error, unknown_call}, State}.
handle_cast(_, State) -> {noreply, State}.
handle_info(bootstrap, State) ->
    Children = supervisor:which_children(maps:get(supervisor, State)),
    {loom_code_project_coordinator, Coordinator, _, _} = lists:keyfind(loom_code_project_coordinator, 1, Children),
    ok = loom_code_project_coordinator:subscribe(Coordinator, self()),
    self() ! next,
    {noreply, State#{coordinator => Coordinator}};
handle_info({task_status, TaskId, Status}, State = #{busy := Busy}) ->
    Next = case Busy of
        #{task_id := TaskId} when Status =/= waiting_for_context ->
            %% Subscription messages can lag behind the task's persisted state.
            case waiting(maps:get(options, State), TaskId) of true -> State; false -> finish({error, task_changed}, State) end;
        _ -> State
    end,
    self() ! next,
    {noreply, Next};
handle_info(next, State = #{busy := undefined}) -> {noreply, start_next(State)};
handle_info({question_result, Pid, Result}, State = #{busy := #{pid := Pid}}) ->
    {noreply, finish(Result, State)};
handle_info({question_deadline, Pid}, State = #{busy := #{pid := Pid}}) ->
    {noreply, finish({error, timeout}, State)};
handle_info({question_invalidated, Id, Version}, State = #{busy := #{id := Id, version := Version}}) ->
    {noreply, finish({error, question_invalidated}, State)};
handle_info({'DOWN', Ref, process, Pid, _}, State = #{busy := #{pid := Pid, monitor := Ref}}) ->
    {noreply, finish({error, planner_stopped}, State)};
handle_info(_, State) -> {noreply, State}.

terminate(_, #{busy := Busy}) -> stop_job(Busy).

valid_config(false) -> true;
valid_config(Config) when is_map(Config) ->
    Max = maps:get(max_questions, Config, 10), Timeout = maps:get(timeout_ms, Config, 60000),
    is_integer(Max) andalso Max > 0 andalso Max =< 100 andalso
    is_integer(Timeout) andalso Timeout > 0 andalso Timeout =< 300000 andalso
    is_atom(maps:get(adapter, Config, loom_planner_adapter_claude)) andalso
    is_map(maps:get(adapter_options, Config, #{}));
valid_config(_) -> false.

start_next(State = #{project := Project}) ->
    %% Stored waiting tasks may outlive their processes after a project restart.
    %% A project stopped for reconciliation must not launch new clarification.
    case loom_code_store:get(loom_code_services:store(maps:get(options, State)), projects, Project#project.id) of
        {ok, #project{status = active}} -> start_active(State);
        _ -> State
    end.

start_active(State = #{project := Project, config := Config}) ->
    Requests = case loom_code_services:available(loom_code_services:context(maps:get(options, State))) of false -> []; true -> loom_code_services:context_call(maps:get(options, State), requests, [Project#project.id]) end,
    Candidates = [I || I = #{recipient := planner, status := pending, planner_status := unattempted}
                      <- Requests, waiting(maps:get(options, State), maps:get(task_id, I))],
    case Candidates of
        [] -> State;
        [#{id := Id, task_id := TaskId}|_] ->
            Limits = case Config of false -> #{}; _ -> Config end,
            Timeout = maps:get(timeout_ms, Limits, 60000),
            case loom_code_services:context_call(maps:get(options, State), claim_question, [Id, Project#project.id, maps:get(max_questions, Limits, 10), Timeout]) of
                {ok, Question = #{event_id := Version}} ->
                    case Config of
                        false ->
                            loom_code_services:context_call(maps:get(options, State), finish_question, [Id, Version, {ok, #{
                                <<"decision">> => <<"operator">>, <<"answer">> => <<>>,
                                <<"reason">> => <<"Planner clarification is disabled; operator answer required">>}}]),
                            self() ! next, State;
                        _ ->
                            Parent = self(),
                            {Pid, Ref} = spawn_opt(fun() ->
                                Result = clarify(Project, TaskId, Question, Config, maps:get(options, State)),
                                Parent ! {question_result, self(), Result}
                            end, [link, monitor]),
                            Timer = erlang:send_after(Timeout, self(), {question_deadline, Pid}),
                            State#{busy => #{pid => Pid, monitor => Ref, timer => Timer,
                                             id => Id, version => Version, task_id => TaskId}}
                    end;
                {error, planner_question_limit} -> self() ! next, State;
                {error, question_not_available} -> self() ! next, State;
                _ -> State
            end
    end.

waiting(Services, TaskId) ->
    case loom_code_store:get(loom_code_services:store(Services), tasks, TaskId) of
        {ok, #task{status = waiting_for_context}} -> true;
        _ -> false
    end.

finish(Result, State = #{busy := Job, coordinator := Coordinator}) ->
    stop_job(Job),
    #{id := Id, version := Version, task_id := TaskId} = Job,
    case loom_code_services:context_call(maps:get(options, State), finish_question, [Id, Version, Result]) of
        {ok, _} ->
            TaskPid = loom_code_project_coordinator:get_task_pid(Coordinator, TaskId),
            loom_code_task:context_resolved(TaskPid);
        _ -> ok
    end,
    self() ! next,
    State#{busy => undefined}.

stop_job(undefined) -> ok;
stop_job(#{pid := Pid, monitor := Ref, timer := Timer}) ->
    erlang:cancel_timer(Timer), erlang:demonitor(Ref, [flush]),
    unlink(Pid), exit(Pid, kill), ok.

clarify(Project, TaskId, Question, Config, Options) ->
    try
        {ok, Task} = loom_code_store:get(loom_code_services:store(Options), tasks, TaskId),
        %% Pin all reads to the waiting task's baseline, even if the target branch advances.
        {ok, Snapshot} = loom_repository_context:open(Options#{base_ref => Task#task.base_commit}),
        Package = #{objective => loom_objective:to_map(Project#project.objective_document),
                    task => #{title => Task#task.title, description => Task#task.description,
                              acceptance_criteria => Task#task.acceptance_criteria},
                    question => maps:get(data, Question),
                    repository_context => loom_repository_context:overview(Snapshot)},
        Adapter = maps:get(adapter, Config, loom_planner_adapter_claude),
        AdapterOptions = maps:merge(maps:get(adapter_options, Config, #{}), maps:with([context_server], Options)),
        Timeout = maps:get(timeout_ms, Config, 60000),
        Runtime = maps:get(runtime_options, AdapterOptions, #{}),
        Bounded = AdapterOptions#{repository_snapshot => Snapshot,
            timeout_ms => min(Timeout, maps:get(timeout_ms, AdapterOptions, Timeout)),
            runtime_options => Runtime#{timeout_ms => min(Timeout, maps:get(timeout_ms, Runtime, Timeout))}},
        Adapter:clarify(Package, Bounded)
    catch _:_ -> {error, clarification_failed} end.
