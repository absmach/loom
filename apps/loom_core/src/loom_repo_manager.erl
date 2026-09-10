%% Repository Manager (PRD §14). This module is the only control-plane
%% surface that mutates repository topology: branches, worktrees, checkout,
%% diff inspection, commit collection, and cleanup.
-module(loom_repo_manager).

-behaviour(gen_server).

-include_lib("loom_store/include/loom_store.hrl").

-export([
    start_link/1,
    prepare_workspace/2,
    prepare_workspace/3,
    prepare_workspace/4,
    create_worktree/4,
    checkout/2,
    diff/1,
    diff/2,
    commits_since/2,
    rebase_onto/2,
    merge_branch/3,
    current_commit/1,
    cleanup_worktree/2
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DEFAULT_BASE_REF, "HEAD").

start_link(Options) ->
    gen_server:start_link(?MODULE, Options, []).

prepare_workspace(Pid, Task) when is_pid(Pid) ->
    gen_server:call(Pid, {prepare_workspace, Task}, infinity).

init(Options) ->
    {ok, Options}.

handle_call({prepare_workspace, Task}, _From, Options) ->
    Reply = case maps:get(repo_path, Options, undefined) of
        undefined -> {ok, Task};
        RepoPath ->
            Root = maps:get(worktrees_root, Options, filename:join(filename:dirname(RepoPath), ".loom-worktrees")),
            BaseRef = case Task#task.base_commit of
                undefined ->
                    case maps:get(merge_enabled, Options, false) andalso Task#task.dependencies =/= [] of
                        true -> maps:get(target_branch, Options, "main");
                        false -> maps:get(base_ref, Options, ?DEFAULT_BASE_REF)
                    end;
                Revision -> Revision
            end,
            prepare_workspace(RepoPath, Root, Task, BaseRef)
    end,
    {reply, Reply, Options};
handle_call(status, _From, Options) ->
    {reply, Options, Options};
handle_call(_Message, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(_Message, State) ->
    {noreply, State}.

prepare_workspace(RepoPath, WorktreesRoot, Task) ->
    prepare_workspace(RepoPath, WorktreesRoot, Task, ?DEFAULT_BASE_REF).

prepare_workspace(RepoPath, WorktreesRoot, Task = #task{}, BaseRef) ->
    ok = ensure_dir(WorktreesRoot),
    {ok, BaseCommit0} = git(RepoPath, ["rev-parse", to_list(BaseRef)]),
    BaseCommit = trim(BaseCommit0),
    Branch = task_branch(Task),
    Worktree = task_worktree(WorktreesRoot, Branch, Task),
    ok = create_worktree(RepoPath, Worktree, Branch, BaseCommit),
    {ok, Task#task{base_commit = BaseCommit, branch = Branch, worktree = Worktree}}.

create_worktree(RepoPath, WorktreePath, Branch, BaseCommit) ->
    ok = ensure_dir(filename:dirname(WorktreePath)),
    case git(RepoPath, ["worktree", "add", "-B", to_list(Branch), WorktreePath, to_list(BaseCommit)]) of
        {ok, _} -> ok;
        {error, {ExitStatus, Output}} -> {error, {git_failed, ExitStatus, Output}}
    end.

checkout(WorktreePath, Ref) ->
    case git(WorktreePath, ["checkout", to_list(Ref)]) of
        {ok, _} -> ok;
        {error, {ExitStatus, Output}} -> {error, {git_failed, ExitStatus, Output}}
    end.

diff(WorktreePath) ->
    diff(WorktreePath, "HEAD").

diff(WorktreePath, BaseRef) ->
    git(WorktreePath, ["diff", "--binary", to_list(BaseRef), "--"]).

commits_since(WorktreePath, BaseRef) ->
    case git(WorktreePath, ["log", "--format=%H", lists:concat([to_list(BaseRef), "..HEAD"])]) of
        {ok, Output} ->
            Lines = [Line || Line <- string:split(trim(Output), "\n", all), Line =/= ""],
            {ok, Lines};
        Error ->
            Error
    end.

rebase_onto(WorktreePath, TargetRef) ->
    case git(WorktreePath, ["rebase", to_list(TargetRef)]) of
        {ok, Output} -> {ok, #{output => Output}};
        {error, {ExitStatus, Output}} ->
            _ = git(WorktreePath, ["rebase", "--abort"]),
            {error, {classify_conflict(rebase, Output), ExitStatus, Output}}
    end.

merge_branch(RepoPath, TargetBranch, SourceBranch) ->
    case ensure_clean(RepoPath) of
        ok ->
            case git(RepoPath, ["checkout", to_list(TargetBranch)]) of
                {ok, _} -> do_merge(RepoPath, SourceBranch);
                {error, {ExitStatus, Output}} -> {error, {checkout_failed, ExitStatus, Output}}
            end;
        Error -> Error
    end.

current_commit(RepoPath) ->
    case git(RepoPath, ["rev-parse", "HEAD"]) of
        {ok, Output} -> {ok, trim(Output)};
        {error, {ExitStatus, Output}} -> {error, {git_failed, ExitStatus, Output}}
    end.

cleanup_worktree(RepoPath, WorktreePath) ->
    case git(RepoPath, ["worktree", "remove", "--force", WorktreePath]) of
        {ok, _} ->
            prune_worktrees(RepoPath);
        {error, {128, Output}} ->
            case filelib:is_dir(WorktreePath) of
                true -> {error, {git_failed, 128, Output}};
                false -> prune_worktrees(RepoPath)
            end;
        {error, {ExitStatus, Output}} ->
            {error, {git_failed, ExitStatus, Output}}
    end.

%% ---------------------------------------------------------------------
%% Internal
%% ---------------------------------------------------------------------

prune_worktrees(RepoPath) ->
    case git(RepoPath, ["worktree", "prune"]) of
        {ok, _} -> ok;
        {error, {ExitStatus, Output}} -> {error, {git_failed, ExitStatus, Output}}
    end.

ensure_clean(RepoPath) ->
    case git(RepoPath, ["status", "--porcelain"]) of
        {ok, Output} ->
            case trim(Output) of
                "" -> ok;
                Changes -> {error, {dirty_repository, Changes}}
            end;
        {error, {ExitStatus, Output}} -> {error, {git_failed, ExitStatus, Output}}
    end.

do_merge(RepoPath, SourceBranch) ->
    case git(RepoPath, ["merge", "--no-ff", "--no-edit", to_list(SourceBranch)]) of
        {ok, Output} ->
            {ok, Commit} = current_commit(RepoPath),
            {ok, #{commit_sha => Commit, output => Output}};
        {error, {ExitStatus, Output}} ->
            _ = git(RepoPath, ["merge", "--abort"]),
            {error, {classify_conflict(merge, Output), ExitStatus, Output}}
    end.

classify_conflict(Operation, Output) ->
    Conflict = string:find(string:uppercase(Output), "CONFLICT") =/= nomatch,
    case {Operation, Conflict} of
        {rebase, true} -> rebase_conflict;
        {rebase, false} -> rebase_failed;
        {merge, true} -> merge_conflict;
        {merge, false} -> merge_failed
    end.

task_branch(#task{branch = undefined, id = Id}) ->
    lists:concat(["loom/task-", sanitize_ref_component(to_list(Id))]);
task_branch(#task{branch = Branch}) ->
    to_list(Branch).

task_worktree(WorktreesRoot, Branch, #task{worktree = undefined}) ->
    filename:join(WorktreesRoot, sanitize_path_component(Branch));
task_worktree(_WorktreesRoot, _Branch, #task{worktree = Worktree}) ->
    to_list(Worktree).

sanitize_ref_component(Value) ->
    sanitize(Value, $-).

sanitize_path_component(Value) ->
    sanitize(Value, $_).

sanitize(Value, Replacement) ->
    Clean0 = [
        case is_ref_char(Char) of
            true -> Char;
            false -> Replacement
        end
     || Char <- Value
    ],
    Clean1 = string:trim(Clean0, both, ".-/"),
    case Clean1 of
        "" -> "unnamed";
        _ -> Clean1
    end.

is_ref_char(Char) when Char >= $a, Char =< $z -> true;
is_ref_char(Char) when Char >= $A, Char =< $Z -> true;
is_ref_char(Char) when Char >= $0, Char =< $9 -> true;
is_ref_char($-) -> true;
is_ref_char($_) -> true;
is_ref_char($/) -> true;
is_ref_char($.) -> true;
is_ref_char(_) -> false.

ensure_dir(Path) ->
    ok = filelib:ensure_dir(filename:join(Path, ".keep")),
    ok.

git(Cwd, Args) ->
    run("git", Args, Cwd).

run(Executable, Args, Cwd) ->
    Port = open_port(
        {spawn_executable, os:find_executable(Executable)},
        [binary, exit_status, stderr_to_stdout, use_stdio, {cd, Cwd}, {args, Args}]
    ),
    collect(Port, []).

collect(Port, Acc) ->
    receive
        {Port, {data, Data}} ->
            collect(Port, [Acc, Data]);
        {Port, {exit_status, 0}} ->
            {ok, unicode:characters_to_list(iolist_to_binary(Acc))};
        {Port, {exit_status, Status}} ->
            {error, {Status, unicode:characters_to_list(iolist_to_binary(Acc))}}
    end.

trim(Value) ->
    string:trim(to_list(Value)).

to_list(Value) when is_binary(Value) ->
    unicode:characters_to_list(Value);
to_list(Value) when is_atom(Value) ->
    atom_to_list(Value);
to_list(Value) when is_list(Value) ->
    Value.
