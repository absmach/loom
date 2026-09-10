-module(loom_repository_context_tests).
-include_lib("eunit/include/eunit.hrl").
-export([with_repo/1, git/2]).

committed_snapshot_and_boundaries_test() -> with_repo(fun(Repo) ->
    ok = file:make_symlink("/etc/passwd", filename:join(Repo, "outside")),
    ok = file:write_file(filename:join(Repo, "binary.bin"), <<0, 255>>),
    git(Repo, ["add", "."]), git(Repo, ["commit", "-m", "Boundary fixtures"]),
    {ok, Snapshot} = loom_repository_context:open(#{repo_path => Repo, base_ref => "main"}),
    ok = file:write_file(filename:join(Repo, "README.md"), <<"uncommitted secret\n">>),
    ok = file:write_file(filename:join(Repo, "untracked.txt"), <<"private\n">>),
    {ok, #{content := <<"baseline a.* contract\nsecond line\n">>}} = read(Snapshot, <<"README.md">>),
    lists:foreach(fun(Path) -> ?assertEqual({error, file_not_found}, read(Snapshot, Path)) end,
        [<<"outside">>, <<"untracked.txt">>, <<"../README.md">>, <<"/etc/passwd">>, <<".git/config">>]),
    ?assertEqual({error, not_text_file}, read(Snapshot, <<"binary.bin">>)),
    {ok, #{matches := Matches}} = loom_repository_context:call(Snapshot, <<"loom_search_repository">>, #{<<"query">> => <<"a.*">>}),
    ?assertNotEqual(nomatch, binary:match(Matches, <<"README.md:1:baseline a.* contract">>)),
    ?assertEqual(ok, loom_repository_context:current(Snapshot)),
    git(Repo, ["add", "README.md"]), git(Repo, ["commit", "-m", "Advance baseline"]),
    ?assertEqual({error, repository_changed_during_planning}, loom_repository_context:current(Snapshot)),
    ?assertMatch({ok, #{content := <<"baseline a.* contract\nsecond line\n">>}}, read(Snapshot, <<"README.md">>)),
    ?assertEqual({error, invalid_arguments}, loom_repository_context:call(Snapshot, <<"loom_read_file">>,
        #{<<"path">> => <<"README.md">>, <<"revision">> => <<"HEAD">>}))
end).

pagination_and_size_limits_test() -> with_repo(fun(Repo) ->
    ok = file:write_file(filename:join(Repo, "a.txt"), binary:copy(<<"line\n">>, 3000)),
    ok = file:write_file(filename:join(Repo, "large.txt"), binary:copy(<<"x">>, 65537)),
    ok = file:write_file(filename:join(Repo, "long-line.txt"), binary:copy(<<"x">>, 9000)),
    git(Repo, ["add", "."]), git(Repo, ["commit", "-m", "Size fixtures"]),
    {ok, Snapshot} = loom_repository_context:open(#{repo_path => Repo}),
    {ok, #{files := [First], next_cursor := First, truncated := true}} =
        loom_repository_context:call(Snapshot, <<"loom_list_files">>, #{<<"limit">> => 1}),
    {ok, #{files := Rest}} = loom_repository_context:call(Snapshot, <<"loom_list_files">>, #{<<"after">> => First}),
    ?assertNot(lists:member(First, Rest)),
    {ok, #{content := <<"line\nline">>, next_line := 3}} = loom_repository_context:call(Snapshot,
        <<"loom_read_file">>, #{<<"path">> => <<"a.txt">>, <<"limit">> => 2}),
    ?assertEqual({error, file_too_large}, read(Snapshot, <<"large.txt">>)),
    ?assertEqual({error, line_too_large}, read(Snapshot, <<"long-line.txt">>)),
    {ok, #{matches := Matches, truncated := true}} = loom_repository_context:call(Snapshot,
        <<"loom_search_repository">>, #{<<"query">> => <<"line">>, <<"prefix">> => <<"a.txt">>}),
    ?assert(byte_size(Matches) =< 8192),
    ?assertEqual({error, invalid_arguments}, loom_repository_context:call(Snapshot,
        <<"loom_list_files">>, #{<<"limit">> => 101})),
    ?assertEqual({error, invalid_arguments}, loom_repository_context:call(Snapshot,
        <<"loom_search_repository">>, #{<<"query">> => <<0>>})),
    Context = loom_repository_context:overview(Snapshot),
    ?assertMatch([#{path := <<"README.md">>}], maps:get(instructions, Context))
end).

read(Snapshot, Path) -> loom_repository_context:call(Snapshot, <<"loom_read_file">>, #{<<"path">> => Path}).
with_repo(Fun) ->
    Repo = filename:join("/tmp", "loom-context-test-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Repo),
    try
        git(Repo, ["init", "-b", "main"]),
        git(Repo, ["config", "user.name", "Loom test"]),
        git(Repo, ["config", "user.email", "test@example.invalid"]),
        ok = file:write_file(filename:join(Repo, "README.md"), <<"baseline a.* contract\nsecond line\n">>),
        git(Repo, ["add", "."]), git(Repo, ["commit", "-m", "Initial fixture"]),
        Fun(Repo)
    after file:del_dir_r(Repo) end.
git(Repo, Args) ->
    Port = open_port({spawn_executable, os:find_executable("git")},
                    [in, binary, exit_status, stderr_to_stdout, {cd, Repo}, {args, Args}]),
    collect(Port, []).
collect(Port, Acc) -> receive
    {Port, {data, Data}} -> collect(Port, [Data|Acc]);
    {Port, {exit_status, 0}} -> iolist_to_binary(lists:reverse(Acc));
    {Port, {exit_status, Code}} -> error({git_failed, Code, iolist_to_binary(lists:reverse(Acc))})
after 5000 -> error(git_timeout) end.
