-module(loom_review_coordinator).

-behaviour(gen_server).

-include("loom_code_store.hrl").

-export([start_link/3, status/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    project_sup,
    project,
    coordinator,
    options = #{},
    reviews = #{}
}).

start_link(ProjectSup, Project, Options) ->
    gen_server:start_link(?MODULE, {ProjectSup, Project, Options}, []).

status(Pid) ->
    gen_server:call(Pid, status).

init({ProjectSup, Project, Options}) ->
    self() ! bootstrap,
    {ok, #state{project_sup = ProjectSup, project = Project, options = Options}}.

handle_call(status, _From, State) ->
    {reply, #{reviews => State#state.reviews}, State};
handle_call(_Message, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(bootstrap, State = #state{project_sup = ProjectSup, options = Options}) ->
    Coordinator = find_sibling(ProjectSup, loom_code_project_coordinator),
    State1 = State#state{coordinator = Coordinator},
    case maps:get(review_enabled, Options, false) of
        true ->
            ok = loom_code_project_coordinator:subscribe(Coordinator, self()),
            #{task_status := Statuses} = loom_code_project_coordinator:get_status(Coordinator),
            maps:foreach(fun(TaskId, reviewing) -> self() ! {task_status, TaskId, reviewing}; (_, _) -> ok end, Statuses),
            {noreply, State1};
        false ->
            {noreply, State1}
    end;
handle_info({task_status, TaskId, reviewing}, State) ->
    {noreply, maybe_start_review(TaskId, State)};
handle_info({review_completed, ReviewerPid, Result}, State) ->
    {noreply, finish_review(ReviewerPid, Result, State)};
handle_info({'DOWN', Monitor, process, ReviewerPid, Reason}, State) ->
    {noreply, reviewer_down(Monitor, ReviewerPid, Reason, State)};
handle_info(_Message, State) ->
    {noreply, State}.

maybe_start_review(TaskId, State = #state{reviews = Reviews}) ->
    AlreadyRunning = lists:any(
        fun(#{task_id := ReviewingTaskId}) -> ReviewingTaskId =:= TaskId end,
        maps:values(Reviews)
    ),
    case AlreadyRunning of
        true -> State;
        false ->
            TaskPid = loom_code_project_coordinator:get_task_pid(State#state.coordinator, TaskId),
            Task = loom_code_task:get_task(TaskPid),
            Package = review_package(Task),
            Adapter = maps:get(review_adapter, State#state.options, loom_review_adapter_claude),
            AdapterOptions = maps:get(review_options, State#state.options, #{}),
            Owner = self(),
            Fun = fun() ->
                Owner ! {review_completed, self(), Adapter:review(Package, AdapterOptions)}
            end,
            %% A supervised job dies with the project tree on a coordinator-crash
            %% restart instead of outliving it as an orphaned spawn_monitor.
            {ok, ReviewerPid} = loom_job_sup:start_job(job_sup(State), Fun),
            Monitor = erlang:monitor(process, ReviewerPid),
            Entry = #{task_id => TaskId, task_pid => TaskPid, monitor => Monitor},
            State#state{reviews = maps:put(ReviewerPid, Entry, Reviews)}
    end.

job_sup(State) -> find_sibling(State#state.project_sup, loom_job_sup).

finish_review(ReviewerPid, Result, State = #state{reviews = Reviews}) ->
    case maps:take(ReviewerPid, Reviews) of
        error -> State;
        {#{task_pid := TaskPid, monitor := Monitor}, Reviews1} ->
            _ = erlang:demonitor(Monitor, [flush]),
            ReviewResult = normalize_result(Result),
            apply_review(State#state.options, TaskPid, ReviewResult, State#state.project),
            State#state{reviews = Reviews1}
    end.

reviewer_down(Monitor, ReviewerPid, normal, State) ->
    case maps:get(ReviewerPid, State#state.reviews, undefined) of
        #{monitor := Monitor} -> State;
        _ -> State
    end;
reviewer_down(Monitor, ReviewerPid, Reason, State = #state{reviews = Reviews}) ->
    case maps:take(ReviewerPid, Reviews) of
        {#{task_pid := TaskPid, monitor := Monitor}, Reviews1} ->
            Review = #{
                verdict => revision_required,
                feedback => iolist_to_binary(io_lib:format("Reviewer crashed: ~tp", [Reason])),
                findings => [],
                reviewer_error => Reason
            },
            apply_review(State#state.options, TaskPid, Review, State#state.project),
            State#state{reviews = Reviews1};
        _ -> State
    end.

normalize_result({ok, Review}) when is_map(Review) ->
    Verdict = normalize_verdict(map_get(Review, verdict, undefined)),
    Feedback = map_get(Review, feedback, undefined),
    Findings = map_get(Review, findings, undefined),
    case {Verdict, is_binary(Feedback), valid_findings(Findings)} of
        {invalid, _, _} -> failure_review({invalid_verdict, map_get(Review, verdict, undefined)});
        {_, false, _} -> failure_review({invalid_feedback, Feedback});
        {_, _, false} -> failure_review({invalid_findings, Findings});
        {_, true, true} -> #{
            verdict => Verdict,
            feedback => Feedback,
            findings => Findings,
            runtime => maps:get(runtime, Review, #{})
        }
    end;
normalize_result({error, Reason}) ->
    failure_review(Reason);
normalize_result(Other) ->
    failure_review({invalid_adapter_result, Other}).

failure_review(Reason) ->
    #{
        verdict => revision_required,
        feedback => iolist_to_binary(io_lib:format("Review adapter failed: ~tp", [Reason])),
        findings => [],
        reviewer_error => Reason
    }.

apply_review(Services, TaskPid, Review, Project) ->
    Task = loom_code_task:get_task(TaskPid),
    Verdict = maps:get(verdict, Review),
    ReviewRecord = #review{
        id = loom_code_store:next_id(loom_code_services:store(Services), "review"),
        project_id = Task#task.project_id,
        task_id = Task#task.id,
        verdict = Verdict,
        feedback = maps:get(feedback, Review),
        findings = maps:get(findings, Review),
        autonomy_level = Project#project.autonomy_level,
        runtime = maps:get(runtime, Review, #{}),
        at = erlang:system_time(second)
    },
    ok = loom_code_store:put(loom_code_services:store(Services), reviews, ReviewRecord),
    ok = loom_code_task:review_result(TaskPid, Verdict, Review).

review_package(Task) ->
    #{
        task_id => Task#task.id,
        title => Task#task.title,
        description => Task#task.description,
        acceptance_criteria => Task#task.acceptance_criteria,
        expected_files => Task#task.expected_files,
        branch => Task#task.branch,
        worktree => Task#task.worktree,
        validation => latest(Task#task.validation_history),
        diff => task_diff(Task),
        commits => task_commits(Task)
    }.

task_diff(#task{worktree = undefined}) -> <<>>;
task_diff(#task{worktree = Worktree, base_commit = BaseCommit}) ->
    Base = case BaseCommit of undefined -> "HEAD"; _ -> BaseCommit end,
    case loom_repo_manager:diff(Worktree, Base) of
        {ok, Diff} -> unicode:characters_to_binary(Diff);
        {error, Reason} -> iolist_to_binary(io_lib:format("Diff unavailable: ~tp", [Reason]))
    end.

task_commits(#task{worktree = undefined}) -> [];
task_commits(#task{worktree = Worktree, base_commit = BaseCommit}) ->
    Base = case BaseCommit of undefined -> "HEAD"; _ -> BaseCommit end,
    case loom_repo_manager:commits_since(Worktree, Base) of
        {ok, Commits} -> [unicode:characters_to_binary(Commit) || Commit <- Commits];
        {error, _Reason} -> []
    end.

latest([]) -> #{};
latest(Items) -> lists:last(Items).

normalize_verdict(accept) -> accept;
normalize_verdict(reject) -> reject;
normalize_verdict(revision_required) -> revision_required;
normalize_verdict(<<"accept">>) -> accept;
normalize_verdict(<<"reject">>) -> reject;
normalize_verdict(<<"revision_required">>) -> revision_required;
normalize_verdict(_) -> invalid.

valid_findings(Findings) when is_list(Findings) ->
    lists:all(fun erlang:is_binary/1, Findings);
valid_findings(_) ->
    false.

map_get(Map, Key, Default) ->
    maps:get(Key, Map, maps:get(atom_to_binary(Key), Map, Default)).

find_sibling(SupPid, ChildId) ->
    {value, {_, Pid, _, _}} = lists:search(
        fun({Id, _, _, _}) -> Id =:= ChildId end,
        supervisor:which_children(SupPid)
    ),
    Pid.
