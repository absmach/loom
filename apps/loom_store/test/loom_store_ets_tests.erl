-module(loom_store_ets_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

setup() ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init().

put_get_delete_test() ->
    setup(),
    Id = loom_store:next_id(<<"project">>),
    Project = #project{id = Id, requested_by = <<"alice">>},
    ok = loom_store:put(projects, Project),
    {ok, Got} = loom_store:get(projects, Id),
    ?assertEqual(Project, Got),
    ok = loom_store:delete(projects, Id),
    ?assertEqual({error, not_found}, loom_store:get(projects, Id)).

list_by_test() ->
    setup(),
    T1 = #task{id = loom_store:next_id(<<"task">>), project_id = <<"p1">>, status = ready},
    T2 = #task{id = loom_store:next_id(<<"task">>), project_id = <<"p2">>, status = ready},
    ok = loom_store:put(tasks, T1),
    ok = loom_store:put(tasks, T2),
    P1Tasks = loom_store:list_by(tasks, fun(T) -> T#task.project_id =:= <<"p1">> end),
    ?assertEqual([T1], P1Tasks).

next_id_uniqueness_test() ->
    setup(),
    Ids = [loom_store:next_id(<<"task">>) || _ <- lists:seq(1, 50)],
    ?assertEqual(length(Ids), length(lists:usort(Ids))).

events_ordered_by_id_test() ->
    setup(),
    ProjectId = <<"proj-events">>,
    E1 = #event{id = loom_store:next_event_id(), project_id = ProjectId, type = project_created},
    E2 = #event{id = loom_store:next_event_id(), project_id = ProjectId, type = task_created},
    Other = #event{id = loom_store:next_event_id(), project_id = <<"other">>, type = project_created},
    ok = loom_store:append_event(E2),
    ok = loom_store:append_event(E1),
    ok = loom_store:append_event(Other),
    ?assertEqual([E1, E2], loom_store:list_events(ProjectId)).
