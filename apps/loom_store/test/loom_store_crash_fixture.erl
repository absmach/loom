%% Invoked in disposable VMs by loom_store_generic_tests. halt/2 deliberately
%% skips orderly application shutdown and pending IO flushing.
-module(loom_store_crash_fixture).
-include("loom_store.hrl").
-export([run/0]).

run() ->
    [Dir, Mode] = init:get_plain_arguments(),
    application:set_env(mnesia, dir, Dir),
    {ok, Store} = loom_store:open(<<"crash-profile">>),
    P = #project{id = <<"acknowledged">>, status = completed, planning_context = #{workflow => #{
        created_at => 1000, finished_at => 1100, context => #{scope => #{tenant => <<"crash">>}},
        revision => 1, commands => #{<<"command">> => #{digest => <<"digest">>, reply => accepted}}}}},
    E = #execution{id = <<"intent">>, project_id = P#project.id,
        result = #{intent => #{operation_id => <<"stable-operation">>}}},
    case Mode of
        "commit" ->
            ok = loom_store:commit(Store, [{projects, P#project.id, {error, not_found}}],
                [{projects, P}, {executions, E}], [#event{project_id = P#project.id, type = committed}]),
            erlang:halt(0, [{flush, false}]);
        "interrupt" ->
            loom_store:transaction(Store, fun() ->
                loom_store:put(Store, projects, P#project{status = failed, planning_context = #{workflow => #{
                    created_at => 2000, finished_at => 2100, context => #{scope => #{tenant => <<"crash">>}}}}}),
                loom_store:put(Store, executions, #execution{id = <<"partial-intent">>, project_id = P#project.id}),
                loom_store:put(Store, executions, E#execution{project_id = <<"uncommitted-owner">>}),
                loom_store:append_event(Store, #event{id = loom_store:next_event_id(Store),
                    project_id = P#project.id, type = orphan}),
                erlang:halt(0, [{flush, false}])
            end);
        "verify" ->
            {ok, P} = loom_store:get(Store, projects, P#project.id),
            {ok, [P]} = loom_store:workflow_finishes(Store, #{tenant => <<"crash">>}, [completed, failed], 1100, 1101, 1),
            {ok, []} = loom_store:workflow_finishes(Store, #{tenant => <<"crash">>}, [failed], 2100, 2101, 1),
            {ok, E} = loom_store:get(Store, executions, E#execution.id),
            {ok, [E]} = loom_store:workflow_executions(Store, [P#project.id], 1),
            {ok, []} = loom_store:workflow_executions(Store, [<<"uncommitted-owner">>], 1),
            {ok, [P]} = loom_store:workflow_range(Store, #{tenant => <<"crash">>}, 1000, 1001, 1),
            {ok, []} = loom_store:workflow_range(Store, #{tenant => <<"crash">>}, 2000, 2001, 1),
            {error, not_found} = loom_store:get(Store, executions, <<"partial-intent">>),
            [#event{id = 1, type = committed}] = loom_store:list_events(Store, P#project.id),
            2 = loom_store:next_event_id(Store),
            erlang:halt(0)
    end.
