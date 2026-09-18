%% Fresh-VM import, receipt replay and restoration of the real pre-import backup.
-module(loom_import_crash_fixture).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/0]).
run() ->
    [Root, Mode] = init:get_plain_arguments(),
    ok = filelib:ensure_dir(filename:join(Root, "manifest")),
    application:set_env(mnesia, dir, filename:join(Root, case Mode of
        "restore" -> "restored"; "restore-imported" -> "restored-imported"; _ -> "source" end)),
    Scope = maps:get(scope, loom_import_tests:context()),
    case Mode of
        "import" ->
            {Done, Active, Command} = loom_import_tests:seed(),
            {ok, Preview} = loom_import:preview(<<"imported">>, Scope),
            {ok, Receipt} = loom_import:apply(<<"imported">>, Scope, maps:get(digest, Preview)),
            ok = file:write_file(filename:join(Root, "manifest"), term_to_binary({Done, Active, Command, Receipt})),
            ok = mnesia:backup(filename:join(Root, "after-import.backup")),
            erlang:halt(0, [{flush, false}]);
        "reopen" ->
            {Done, Active, Command, Receipt} = manifest(Root),
            {ok, Store} = loom_store:open(<<"imported">>),
            {ok, Receipt} = loom_import:apply(<<"imported">>, Scope, maps:get(digest, Receipt)),
            {ok, Done} = loom_store:get(Store, projects, Done#project.id),
            {ok, Active} = loom_store:get(Store, projects, Active#project.id),
            901 = loom_store:next_event_id(Store),
            {ok, I} = loom_instance:start_link(loom_import_tests:options()),
            ok = gen_server:call(loom_instance:service(I, loom_instance_recovery), ready),
            {ok, #{status := suspended}} = loom_query:get(I, loom_import_tests:context(), #{schema_version => 1, workflow_id => Active#project.id}),
            {ok, _} = loom_control:submit(I, loom_import_tests:context(), Command),
            [] = mnesia:dirty_read(loom_import_host_fixture, invoked),
            erlang:halt(0, [{flush, false}]);
        "restore" ->
            {Done, _, _, Receipt} = manifest(Root),
            ok = mnesia:install_fallback(binary_to_list(maps:get(backup_path, Receipt)), [{scope, local}]),
            {ok, _} = application:ensure_all_started(mnesia),
            {ok, Preview} = loom_import:preview(<<"imported">>, Scope),
            true = maps:get(digest, Receipt) =:= maps:get(digest, Preview),
            false = lists:member(loom_import_receipts, mnesia:system_info(tables)),
            {ok, _} = loom_import:apply(<<"imported">>, Scope, maps:get(digest, Preview)),
            {ok, Store} = loom_store:open(<<"imported">>),
            {ok, Done} = loom_store:get(Store, projects, Done#project.id),
            [{loom_import_host_fixture, evidence, #{receipt := <<"private-receipt">>, fence := retained}}] =
                mnesia:dirty_read(loom_import_host_fixture, evidence),
            erlang:halt(0);
        "restore-imported" ->
            {Done, Active, _, Receipt} = manifest(Root),
            ok = mnesia:install_fallback(filename:join(Root, "after-import.backup"), [{scope, local}]),
            {ok, _} = application:ensure_all_started(mnesia),
            {ok, Receipt} = loom_import:preview(<<"imported">>, Scope),
            {ok, Receipt} = loom_import:apply(<<"imported">>, Scope, maps:get(digest, Receipt)),
            {ok, Store} = loom_store:open(<<"imported">>),
            {ok, Done} = loom_store:get(Store, projects, Done#project.id),
            {ok, Active} = loom_store:get(Store, projects, Active#project.id),
            901 = loom_store:next_event_id(Store),
            erlang:halt(0)
    end.
manifest(Root) -> {ok, B} = file:read_file(filename:join(Root, "manifest")), binary_to_term(B).
