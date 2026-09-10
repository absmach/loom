%% Conservative applicability evidence for claims about a committed repository.
%% This verifies revision/tree relationships, never the truth of an agent's claim.
-module(loom_finding_applicability).
-export([annotate/2]).

-define(BUDGET_MS, 1500).
-define(COMMAND_MS, 250).

annotate(Items, Snapshot) ->
    case lists:any(fun(#{kind := finding}) -> true; (_) -> false end, Items) of
        false -> Items;
        true -> annotate_findings(Items, Snapshot)
    end.

annotate_findings(Items, Snapshot) ->
    Deadline = erlang:monotonic_time(millisecond) + ?BUDGET_MS,
    Target = revision(maps:get(baseline_revision, Snapshot, undefined)),
    Repo = maps:get(repo_path, Snapshot, undefined),
    Ready = prepare(Repo, Target, Deadline),
    {Annotated, _} = lists:mapfoldl(fun
        (#{kind := finding, data := Data} = Item, Cache) ->
            Source = revision(maps:get(<<"source_revision">>, Data, undefined)),
            {Result, Next} = case maps:find(Source, Cache) of
                {ok, Cached} -> {Cached, Cache};
                error ->
                    Checked = check(Source, Target, Ready, Deadline),
                    {Checked, Cache#{Source => Checked}}
            end,
            {Item#{applicability => Result#{source_revision => Source,
                target_revision => Target, scope => committed_repository_tree}}, Next};
        (Item, Cache) -> {Item, Cache}
    end, #{}, Items),
    Annotated.

prepare(_, null, _) -> {error, missing_target_revision};
prepare(undefined, _, _) -> {error, missing_repository};
prepare(null, _, _) -> {error, missing_repository};
prepare(Repo, Target, Deadline) ->
    try filename:absname(unicode:characters_to_list(Repo)) of
        Path ->
            case resolve(Path, Target, Deadline) of
                ok -> {ok, Path};
                {error, unavailable} -> {error, target_revision_unavailable};
                Error -> Error
            end
    catch _:_ -> {error, repository_unavailable} end.

check(null, _, _, _) -> result(unknown, missing_source_revision);
check(_, _, {error, Reason}, _) -> result(unknown, Reason);
check(Source, Source, {ok, _}, _) -> result(verified, same_revision);
check(Source, Target, {ok, Repo}, Deadline) ->
    case resolve(Repo, Source, Deadline) of
        ok -> ancestry(Repo, Source, Target, Deadline);
        {error, unavailable} -> result(unknown, source_revision_unavailable);
        {error, Reason} -> result(unknown, Reason)
    end.

ancestry(Repo, Source, Target, Deadline) ->
    case git(Repo, ["merge-base", "--is-ancestor", binary_to_list(Source),
                    binary_to_list(Target)], Deadline) of
        {ok, 0, _} -> compare_trees(Repo, Source, Target, Deadline);
        {ok, 1, _} -> result(stale, source_not_ancestor);
        {ok, _, _} -> result(unknown, repository_unavailable);
        {error, Reason} -> result(unknown, Reason)
    end.

compare_trees(Repo, Source, Target, Deadline) ->
    %% Comparing root tree OIDs includes modes, submodules, symlinks and every path.
    %% Do not infer applicability from ancestry alone: an intervening change can
    %% invalidate arbitrary prose, whose path or semantic scope is not known.
    case git(Repo, ["rev-parse", "--revs-only", "--end-of-options", binary_to_list(Source) ++ "^{tree}",
                    binary_to_list(Target) ++ "^{tree}"], Deadline) of
        {ok, 0, Output} ->
            case binary:split(string:trim(Output), <<"\n">>, [global]) of
                [Tree, Tree] -> result(verified, unchanged_tree);
                [_, _] -> result(stale, repository_changed);
                _ -> result(unknown, repository_unavailable)
            end;
        {ok, _, _} -> result(unknown, repository_unavailable);
        {error, Reason} -> result(unknown, Reason)
    end.

resolve(Repo, Revision, Deadline) ->
    case git(Repo, ["rev-parse", "--verify", "--end-of-options",
                    binary_to_list(Revision) ++ "^{commit}"], Deadline) of
        {ok, 0, Output} ->
            case string:trim(Output) =:= Revision of true -> ok; false -> {error, unavailable} end;
        {ok, _, _} -> {error, unavailable};
        Error -> Error
    end.

result(Status, Reason) -> #{status => Status, reason => Reason}.
revision(V) when is_list(V) -> revision(unicode:characters_to_binary(V));
revision(V) when is_binary(V) ->
    case re:run(V, <<"^([0-9a-fA-F]{40}|[0-9a-fA-F]{64})$">>, [{capture, none}]) of
        match -> string:lowercase(V);
        nomatch -> null
    end;
revision(_) -> null.

%% Short-lived port ownership prevents late messages reaching the context server.
%% Every batch has a wall-clock budget; exhausted evidence remains explicit.
git(Repo, Args, Deadline) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    case Remaining > 0 of
        false -> {error, verification_budget_exhausted};
        true -> run_git(Repo, Args, min(Remaining, ?COMMAND_MS))
    end.
run_git(Repo, Args, Timeout) ->
    Parent = self(), Ref = make_ref(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        Result = try
            Port = open_port({spawn_executable, os:find_executable("git")},
                [in, binary, exit_status, use_stdio, stderr_to_stdout,
                 {env, [{"GIT_NO_REPLACE_OBJECTS", "1"}, {"GIT_TERMINAL_PROMPT", "0"},
                        {"GIT_DIR", false}, {"GIT_COMMON_DIR", false}, {"GIT_WORK_TREE", false},
                        {"GIT_INDEX_FILE", false}, {"GIT_NAMESPACE", false},
                        {"GIT_OBJECT_DIRECTORY", false}, {"GIT_ALTERNATE_OBJECT_DIRECTORIES", false}]},
                 {args, ["--no-pager", "--no-optional-locks", "-C", Repo] ++ Args}]),
            collect(Port, <<>>, erlang:monotonic_time(millisecond) + Timeout)
        catch _:_ -> {error, repository_unavailable} end,
        Parent ! {Ref, Result}
    end),
    receive
        {Ref, Result} -> erlang:demonitor(Monitor, [flush]), Result;
        {'DOWN', Monitor, process, Pid, _} -> {error, repository_unavailable}
    after Timeout + 25 ->
        exit(Pid, kill), erlang:demonitor(Monitor, [flush]), {error, verification_timeout}
    end.
collect(Port, Output, Deadline) ->
    receive
        {Port, {data, Data}} when byte_size(Output) + byte_size(Data) =< 512 ->
            collect(Port, <<Output/binary, Data/binary>>, Deadline);
        {Port, {data, _}} ->
            try port_close(Port) catch _:_ -> ok end, {error, verification_output_limit};
        {Port, {exit_status, Code}} -> {ok, Code, Output}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        try port_close(Port) catch _:_ -> ok end, {error, verification_timeout}
    end.
