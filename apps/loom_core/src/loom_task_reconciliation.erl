%% Decides, per task, whether restart reconciliation can safely resume it
%% verbatim or must escalate it for a human to look at. Kept separate from
%% loom_project_coordinator so the git-inspection logic -- the one genuinely
%% new, riskier part of restart reconciliation -- stays isolated and
%% independently testable.
-module(loom_task_reconciliation).

-include_lib("loom_store/include/loom_store.hrl").

-export([reconcile/1]).

%% Every status except running was never free to mutate the task's
%% worktree (running is the only state where a coding agent is actually
%% executing), so resuming verbatim is always safe there -- loom_task's own
%% state_enter re-notifies the owner, and the scheduler/review/repair/
%% question/acceptance coordinators already react to a task's current
%% status, not to how it got there. A task interrupted mid-running needs its
%% worktree inspected: entering `running` again would not even redispatch a
%% worker (dispatch happens on `ready`), so it would otherwise sit stuck
%% forever regardless of whether it was actually safe.
reconcile(Task = #task{status = running}) ->
    reconcile_running(Task);
reconcile(Task = #task{}) ->
    {resume, Task}.

reconcile_running(Task = #task{worktree = undefined}) ->
    escalate(Task, no_worktree_recorded);
reconcile_running(Task = #task{worktree = Worktree, base_commit = BaseCommit}) ->
    Base = base_ref(BaseCommit),
    case {loom_repo_manager:commits_since(Worktree, Base), loom_repo_manager:diff(Worktree)} of
        {{ok, []}, {ok, []}} ->
            {resume, Task#task{status = ready}};
        {{ok, _Commits}, {ok, _Diff}} ->
            escalate(Task, running_interrupted_with_worktree_changes);
        _ ->
            %% Fail closed: an inspection error (missing worktree, git
            %% failure) is exactly the kind of uncertainty that must not be
            %% silently treated as safe.
            escalate(Task, worktree_inspection_failed)
    end.

escalate(Task, Reason) ->
    {escalate, Task#task{status = escalated_for_human_review}, Reason}.

base_ref(undefined) -> "HEAD";
base_ref(BaseCommit) -> BaseCommit.
