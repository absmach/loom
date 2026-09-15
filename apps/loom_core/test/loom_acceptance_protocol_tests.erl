-module(loom_acceptance_protocol_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([run/3]).

every_original_criterion_needs_known_evidence_test() ->
    {ok, R} = response(<<"accepted">>, [criterion(1, <<"met">>, [<<"validation:a">>])], []),
    ?assertMatch({ok, #{decision := <<"accepted">>}}, normalize(R)),
    ?assertEqual({error, invalid_acceptance_result}, loom_acceptance:normalize({ok, R}, 2, known())),
    ?assertEqual({error, invalid_acceptance_result}, loom_acceptance:normalize({ok, R}, 0, known())),
    ?assertEqual({error, invalid_acceptance_result}, loom_acceptance:normalize({ok, R}, 1, [])),
    ?assertMatch({error, _}, loom_acceptance:normalize(
        response(<<"accepted">>, [criterion(1, <<"met">>, [])], []), 1, known())),
    ?assertMatch({error, _}, loom_acceptance:normalize(
        response(<<"accepted">>, [criterion(1, <<"met">>, known()), criterion(1, <<"met">>, known())], []), 2, known())).

uncertainty_cannot_accept_or_create_tasks_test() ->
    Unknown = [criterion(1, <<"unknown">>, [])],
    ?assertMatch({ok, #{decision := <<"operator">>}}, loom_acceptance:normalize(response(<<"operator">>, Unknown, []), 1, [])),
    ?assertMatch({error, _}, loom_acceptance:normalize(response(<<"accepted">>, Unknown, []), 1, [])),
    ?assertMatch({error, _}, loom_acceptance:normalize(response(<<"followup">>, Unknown, [task()]), 1, [])),
    ?assertMatch({error, _}, loom_acceptance:normalize(response(<<"operator">>, Unknown, [task()]), 1, [])).

followups_are_nonempty_closed_dags_test() ->
    Unmet = [criterion(1, <<"unmet">>, [])],
    ?assertMatch({ok, #{tasks := [_]}}, loom_acceptance:normalize(response(<<"followup">>, Unmet, [task()]), 1, [])),
    Invalid = [[], [(task())#{<<"dependencies">> => [<<"old-task">>]}],
               [(task())#{<<"dependencies">> => [<<"follow">>]}], [task(), task()],
               [(task())#{<<"acceptance_criteria">> => []}],
               [(task())#{<<"acceptance_criteria">> => [<<" ">>]}],
               [(task())#{<<"autonomy_level">> => <<"trusted">>}], lists:duplicate(11, task())],
    [?assertMatch({error, _}, loom_acceptance:normalize(response(<<"followup">>, Unmet, Ts), 1, [])) || Ts <- Invalid].

protocol_rejects_authority_and_malformed_text_test() ->
    {ok, R} = response(<<"accepted">>, [criterion(1, <<"met">>, known())], []),
    [?assertMatch({error, _}, normalize(Bad)) || Bad <-
        [R#{<<"approve_merge">> => true}, R#{<<"reason">> => <<" ">>},
         R#{<<"reason">> => <<255>>}, R#{<<"decision">> => <<"approve">>},
         R#{<<"reason">> => binary:copy(<<"x">>, 2049)}, R#{<<"tasks">> => [task()]}]],
    ?assert(loom_acceptance:valid_config(false)),
    ?assert(loom_acceptance:valid_config(#{})),
    [?assertNot(loom_acceptance:valid_config(C)) || C <-
        [true, #{max_rounds => 0}, #{max_added_tasks => 101}, #{timeout_ms => 300001}, #{adapter_options => []}]].

followups_preserve_authority_and_descendant_baselines_test() ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init(),
    P = #project{id = <<"p">>, requested_by = <<"owner">>, autonomy_level = supervised},
    Existing = [#task{id = <<"old">>, title = <<"Old">>, description = <<"Prior work">>,
                     worker_type = codex, timeout = 77, retry_policy = #{max_attempts => 4, attempts => 2}}],
    Child = (task())#{<<"id">> => <<"child">>, <<"dependencies">> => [<<"follow">>]},
    {ok, #{tasks := Planned}} = loom_acceptance:normalize(
        response(<<"followup">>, [criterion(1, <<"unmet">>, [])], [task(), Child]), 1, []),
    {ok, [Root, Descendant]} = loom_acceptance:followups(P, Existing, Planned, <<"integrated-revision">>),
    ?assertEqual([<<"old">>], Root#task.dependencies),
    ?assertEqual(<<"integrated-revision">>, Root#task.base_commit),
    ?assertEqual([Root#task.id], Descendant#task.dependencies),
    ?assertEqual(undefined, Descendant#task.base_commit),
    ?assertEqual(supervised, Descendant#task.autonomy_level),
    ?assertEqual(<<"owner">>, Descendant#task.requested_by),
    ?assertEqual(#{max_attempts => 4, attempts => 0}, Descendant#task.retry_policy),
    ?assertEqual({codex, 77}, {Descendant#task.worker_type, Descendant#task.timeout}).

adapter_uses_closed_assessment_schema_test() ->
    {ok, Result} = loom_planner_adapter_claude:assess(#{objective => #{objective => <<"Original objective">>}},
        #{runtime => ?MODULE, runtime_options => #{fixture => closed}}),
    ?assertMatch({ok, _}, normalize(Result)),
    ?assertEqual({error, invalid_acceptance_configuration}, loom_planner_adapter_claude:assess(#{}, #{args => ["override"]})),
    ?assertEqual({error, invalid_acceptance_configuration}, loom_planner_adapter_claude:assess(#{}, #{extra_args => ["override"]})),
    Schema = json:decode(list_to_binary(loom_acceptance:schema())),
    ?assertEqual(false, maps:get(<<"additionalProperties">>, Schema)),
    ?assertEqual(10, maps:get(<<"maxItems">>, maps:get(<<"tasks">>, maps:get(<<"properties">>, Schema)))).

adapter_inspection_is_scoped_read_only_and_revoked_test() ->
    loom_repository_context_tests:with_repo(fun(Repo) ->
        {ok, Context} = loom_context:start_link(),
        try
            {ok, Snapshot} = loom_repository_context:open(#{repo_path => Repo}),
            {ok, Result = #{planning_context := Evidence}} = loom_planner_adapter_claude:assess(#{},
                #{runtime => ?MODULE, repository_snapshot => Snapshot,
                  mcp => #{command => "/bin/true", max_calls => 3}, runtime_options => #{fixture => scoped, timeout_ms => 10000}}),
            ?assertEqual(maps:get(baseline_revision, Snapshot), maps:get(baseline_revision, Evidence)),
            ?assertMatch([#{status := ok, tool := <<"loom_read_file">>}], maps:get(tool_calls, Evidence)),
            ?assertMatch({ok, _}, normalize(Result)),
            Token = erase(acceptance_token),
            ?assertEqual({error, unauthorized}, loom_context:call(Token, <<"tools/list">>, #{}))
        after gen_server:stop(Context) end
    end).

run(_, Args, #{fixture := Mode} = Options) ->
    ?assert(lists:member("--strict-mcp-config", Args)),
    ["--tools", ""|_] = lists:dropwhile(fun(A) -> A =/= "--tools" end, Args),
    ?assertNotEqual(nomatch, string:find(lists:last(Args), "ORIGINAL objective")),
    case Mode of
        closed -> ?assert(lists:member("{\"mcpServers\":{}}", Args));
        scoped ->
            ?assert(lists:member("mcp__loom__loom_read_file", Args)),
            ?assertNot(lists:member("mcp__loom__loom_publish_finding", Args)),
            Token = unicode:characters_to_binary(maps:get("LOOM_MCP_TOKEN", maps:get(env, Options))),
            put(acceptance_token, Token),
            {ok, #{tools := Tools}} = loom_context:call(Token, <<"tools/list">>, #{}),
            ?assertEqual([<<"loom_list_files">>, <<"loom_read_file">>, <<"loom_search_repository">>],
                         [maps:get(name, T) || T <- Tools]),
            {ok, _} = loom_context:call(Token, <<"loom_read_file">>, #{<<"path">> => <<"README.md">>})
    end,
    {ok, R} = response(<<"accepted">>, [criterion(1, <<"met">>, known())], []),
    {ok, #{output => iolist_to_binary(json:encode(R))}}.

known() -> [<<"validation:a">>].
normalize(R) -> loom_acceptance:normalize({ok, R}, 1, known()).
response(Decision, Criteria, Tasks) -> {ok, #{<<"decision">> => Decision, <<"reason">> => <<"Assessment reasoning">>,
    <<"criteria">> => Criteria, <<"tasks">> => Tasks}}.
criterion(Index, Status, Refs) -> #{<<"index">> => Index, <<"status">> => Status,
    <<"explanation">> => <<"Observable criterion assessment">>, <<"evidence_ids">> => Refs}.
task() -> #{<<"id">> => <<"follow">>, <<"title">> => <<"Close acceptance gap">>,
    <<"description">> => <<"Implement missing objective behavior">>,
    <<"acceptance_criteria">> => [<<"Missing behavior is covered by a passing test">>], <<"dependencies">> => []}.
