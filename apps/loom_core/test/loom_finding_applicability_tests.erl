-module(loom_finding_applicability_tests).
-include_lib("eunit/include/eunit.hrl").

committed_revision_and_tree_evidence_test() -> with_repo(fun(Repo) ->
    Initial = head(Repo),
    ?assertMatch(#{status := verified, reason := same_revision, target_revision := Initial},
        check(Repo, Initial, string:uppercase(Initial))),
    git(Repo, ["commit", "--allow-empty", "-m", "No tree change"]),
    Unchanged = head(Repo),
    ?assertMatch(#{status := verified, reason := unchanged_tree}, check(Repo, Unchanged, Initial)),
    ok = file:write_file(filename:join(Repo, "README.md"), <<"changed contract\n">>),
    git(Repo, ["add", "."]), git(Repo, ["commit", "-m", "Change tree"]),
    Changed = head(Repo),
    ?assertMatch(#{status := stale, reason := repository_changed}, check(Repo, Changed, Initial)),
    %% Even a descendant source with the same tree is not part of the older target.
    ?assertMatch(#{status := stale, reason := source_not_ancestor}, check(Repo, Initial, Unchanged)),
    %% Moving HEAD and dirty files cannot change a captured baseline's meaning.
    ok = file:write_file(filename:join(Repo, "README.md"), <<"dirty contract\n">>),
    ?assertMatch(#{status := verified, reason := same_revision,
                   scope := committed_repository_tree}, check(Repo, Initial, Initial))
end).

unmerged_identical_tree_is_stale_test() -> with_repo(fun(Repo) ->
    Initial = head(Repo),
    git(Repo, ["checkout", "-b", "sibling"]),
    git(Repo, ["commit", "--allow-empty", "-m", "Sibling finding"]),
    Sibling = head(Repo),
    git(Repo, ["checkout", "main"]),
    git(Repo, ["commit", "--allow-empty", "-m", "Target branch"]),
    Target = head(Repo),
    ?assertMatch(#{status := verified, reason := unchanged_tree}, check(Repo, Target, Initial)),
    ?assertMatch(#{status := stale, reason := source_not_ancestor}, check(Repo, Target, Sibling)),
    git(Repo, ["merge", "--no-edit", "sibling"]),
    ?assertMatch(#{status := verified, reason := unchanged_tree}, check(Repo, head(Repo), Sibling))
end).

missing_evidence_is_unknown_test() -> with_repo(fun(Repo) ->
    Target = head(Repo), Missing = binary:copy(<<"a">>, 40),
    ?assertMatch(#{status := unknown, reason := source_revision_unavailable}, check(Repo, Target, Missing)),
    %% Matching submitted strings alone do not verify any object.
    ?assertMatch(#{status := unknown, reason := target_revision_unavailable}, check(Repo, Missing, Missing)),
    ?assertMatch(#{status := unknown, reason := missing_source_revision}, check(Repo, Target, undefined)),
    ?assertMatch(#{status := unknown, reason := missing_target_revision}, check(Repo, undefined, Target)),
    ?assertMatch(#{status := unknown, reason := missing_repository}, check(undefined, Target, Target)),
    Blob = string:trim(git(Repo, ["rev-parse", "HEAD:README.md"])),
    ?assertMatch(#{status := unknown, reason := source_revision_unavailable}, check(Repo, Target, Blob)),
    git(Repo, ["tag", "-a", "fixture", "-m", "Annotated tag"]),
    Tag = string:trim(git(Repo, ["rev-parse", "fixture"])),
    ?assertMatch(#{status := unknown, reason := source_revision_unavailable}, check(Repo, Target, Tag))
end).

non_findings_and_claims_are_preserved_test() ->
    Finding = #{kind => finding, data => #{<<"summary">> => <<"Claim remains untrusted">>}},
    Question = #{kind => question, data => #{<<"question">> => <<"Proceed?">>}},
    [Checked, Question] = loom_finding_applicability:annotate([Finding, Question], #{}),
    ?assertEqual(Finding, maps:remove(applicability, Checked)),
    ?assertMatch(#{status := unknown}, maps:get(applicability, Checked)).

verification_timeout_and_output_limit_are_unknown_test() ->
    Dir = filename:join("/tmp", "loom-finding-budget-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir), Git = filename:join(Dir, "git"),
    OriginalPath = os:getenv("PATH"),
    try
        true = os:putenv("PATH", Dir ++ ":" ++ OriginalPath),
        ok = file:write_file(Git, <<"#!/bin/sh\nexec /bin/sleep 1\n">>),
        ok = file:change_mode(Git, 8#755),
        Revision = binary:copy(<<"a">>, 40),
        Started = erlang:monotonic_time(millisecond),
        ?assertMatch(#{status := unknown, reason := verification_timeout}, check(Dir, Revision, Revision)),
        ?assert(erlang:monotonic_time(millisecond) - Started < 1000),
        ok = file:write_file(Git, [<<"#!/bin/sh\nprintf '%s' '">>, binary:copy(<<"x">>, 600), <<"'\n">>]),
        ?assertMatch(#{status := unknown, reason := verification_output_limit}, check(Dir, Revision, Revision)),
        %% Context without findings does not spend its budget opening Git.
        Question = #{kind => question},
        ?assertEqual([Question], loom_finding_applicability:annotate([Question],
            #{repo_path => Dir, baseline_revision => Revision}))
    after true = os:putenv("PATH", OriginalPath), file:del_dir_r(Dir) end.

check(Repo, Target, Source) ->
    [#{applicability := Result}] = loom_finding_applicability:annotate(
        [#{kind => finding, data => #{<<"source_revision">> => Source}}],
        #{repo_path => Repo, baseline_revision => Target}),
    Result.
head(Repo) -> string:trim(git(Repo, ["rev-parse", "HEAD"])).
git(Repo, Args) -> loom_repository_context_tests:git(Repo, Args).
with_repo(Fun) -> loom_repository_context_tests:with_repo(Fun).
