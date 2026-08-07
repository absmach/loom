-module(loom_api).

-include_lib("loom_store/include/loom_store.hrl").

-export([submit/1, status/1, approve/2, projects/0]).

submit(Markdown) ->
    case loom_planner:plan_and_start(loom_planner, Markdown) of
        {ok, #{project := Project, tasks := Tasks}} ->
            {ok, #{project_id => Project#project.id, task_count => length(Tasks)}};
        {error, Reason} ->
            {error, Reason}
    end.

status(ProjectId) ->
    case loom_store:get(projects, ProjectId) of
        {ok, Project} ->
            Tasks = project_tasks(ProjectId),
            {ok, #{
                project => project_map(Project),
                tasks => [task_map(Task) || Task <- Tasks],
                merges => [merge_map(Merge) || Merge <- project_merges(ProjectId)]
            }};
        {error, not_found} ->
            {error, project_not_found}
    end.

approve(TaskId, ApprovedBy) ->
    case loom_store:get(tasks, TaskId) of
        {ok, Task} -> approve_task(Task, ApprovedBy);
        {error, not_found} -> {error, task_not_found}
    end.

projects() ->
    Stored = lists:sort(fun(A, B) -> A#project.id =< B#project.id end, loom_store:list(projects)),
    {ok, [project_map(Project) || Project <- Stored]}.

approve_task(Task, ApprovedBy) ->
    case loom_project_sup_sup:project_pid(Task#task.project_id) of
        {ok, ProjectSup} ->
            MergeCoordinator = find_child(ProjectSup, loom_merge_coordinator),
            case loom_merge_coordinator:approve(MergeCoordinator, Task#task.id, ApprovedBy) of
                ok -> {ok, #{task_id => Task#task.id, approved_by => ApprovedBy}};
                {error, Reason} -> {error, Reason}
            end;
        {error, not_found} ->
            {error, project_not_running}
    end.

project_tasks(ProjectId) ->
    lists:sort(fun(A, B) -> A#task.id =< B#task.id end,
        loom_store:list_by(tasks, fun(Task) -> Task#task.project_id =:= ProjectId end)).

project_merges(ProjectId) ->
    lists:sort(fun(A, B) -> A#merge.at =< B#merge.at end,
        loom_store:list_by(merges, fun(Merge) -> Merge#merge.project_id =:= ProjectId end)).

project_map(Project) ->
    #{
        id => Project#project.id,
        status => Project#project.status,
        requested_by => Project#project.requested_by,
        autonomy_level => Project#project.autonomy_level,
        created_at => Project#project.created_at
    }.

task_map(Task) ->
    #{
        id => Task#task.id,
        title => Task#task.title,
        status => Task#task.status,
        dependencies => Task#task.dependencies,
        branch => Task#task.branch
    }.

merge_map(Merge) ->
    #{
        task_id => Merge#merge.task_id,
        status => Merge#merge.status,
        source_branch => Merge#merge.source_branch,
        target_branch => Merge#merge.target_branch,
        commit_sha => Merge#merge.commit_sha,
        approved_by => Merge#merge.approved_by
    }.

find_child(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.
