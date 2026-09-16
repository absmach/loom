-module(loom_store_mnesia_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

setup() ->
    setup(make_tmp_dir()).

setup(Dir) ->
    _ = application:stop(mnesia),
    ok = application:set_env(mnesia, dir, Dir),
    ok = application:set_env(loom_code_store, backend, loom_code_store_mnesia),
    ok = loom_code_store:init().

put_get_delete_test() ->
    setup(),
    Id = loom_code_store:next_id(<<"project">>),
    Project = #project{id = Id, requested_by = <<"alice">>},
    ok = loom_code_store:put(projects, Project),
    {ok, Got} = loom_code_store:get(projects, Id),
    ?assertEqual(Project, Got),
    ok = loom_code_store:delete(projects, Id),
    ?assertEqual({error, not_found}, loom_code_store:get(projects, Id)).

list_by_test() ->
    setup(),
    T1 = #task{id = loom_code_store:next_id(<<"task">>), project_id = <<"p1">>, status = ready},
    T2 = #task{id = loom_code_store:next_id(<<"task">>), project_id = <<"p2">>, status = ready},
    ok = loom_code_store:put(tasks, T1),
    ok = loom_code_store:put(tasks, T2),
    P1Tasks = loom_code_store:list_by(tasks, fun(T) -> T#task.project_id =:= <<"p1">> end),
    ?assertEqual([T1], P1Tasks).

next_id_uniqueness_test() ->
    setup(),
    Ids = [loom_code_store:next_id(<<"task">>) || _ <- lists:seq(1, 50)],
    ?assertEqual(length(Ids), length(lists:usort(Ids))).

events_ordered_by_id_test() ->
    setup(),
    ProjectId = <<"proj-events">>,
    E1 = #event{id = loom_code_store:next_event_id(), project_id = ProjectId, type = project_created},
    E2 = #event{id = loom_code_store:next_event_id(), project_id = ProjectId, type = task_created},
    Other = #event{id = loom_code_store:next_event_id(), project_id = <<"other">>, type = project_created},
    ok = loom_code_store:append_event(E2),
    ok = loom_code_store:append_event(E1),
    ok = loom_code_store:append_event(Other),
    ?assertEqual([E1, E2], loom_code_store:list_events(ProjectId)).

%% The whole point of this backend: data written before a restart is still
%% there afterward. Stopping and starting the mnesia application against the
%% same on-disk directory (without recreating the schema) stands in for a
%% full node restart, without needing to actually restart the BEAM.
records_and_event_order_survive_a_restart_test() ->
    Dir = make_tmp_dir(),
    setup(Dir),
    ProjectId = <<"proj-restart">>,
    Project = #project{id = ProjectId, requested_by = <<"alice">>, status = active},
    ok = loom_code_store:put(projects, Project),
    E1 = #event{id = loom_code_store:next_event_id(), project_id = ProjectId, type = project_created},
    ok = loom_code_store:append_event(E1),

    ok = application:stop(mnesia),
    {ok, _} = application:ensure_all_started(mnesia),
    %% Re-run init/0 as loom_store_app would on the next boot: it must find
    %% the existing schema and tables rather than fail or reset them.
    ok = loom_code_store_mnesia:init(),

    ?assertEqual({ok, Project}, loom_code_store:get(projects, ProjectId)),
    ?assertEqual([E1], loom_code_store:list_events(ProjectId)),

    %% A new event after the restart must sort after the pre-restart one:
    %% proof the id counter did not reset to a low value on restart.
    E2 = #event{id = loom_code_store:next_event_id(), project_id = ProjectId, type = task_created},
    ok = loom_code_store:append_event(E2),
    ?assertEqual([E1, E2], loom_code_store:list_events(ProjectId)),
    ?assert(E2#event.id > E1#event.id).

counters_do_not_collide_across_a_restart_test() ->
    Dir = make_tmp_dir(),
    setup(Dir),
    Before = [loom_code_store:next_id(<<"task">>) || _ <- lists:seq(1, 10)],

    ok = application:stop(mnesia),
    {ok, _} = application:ensure_all_started(mnesia),
    ok = loom_code_store_mnesia:init(),

    After = [loom_code_store:next_id(<<"task">>) || _ <- lists:seq(1, 10)],
    All = Before ++ After,
    ?assertEqual(length(All), length(lists:usort(All))).

make_tmp_dir() ->
    Dir = filename:join("/tmp", "loom-mnesia-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, ".keep")),
    Dir.
