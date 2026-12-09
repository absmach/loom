#!/usr/bin/env escript
%%! +S 2:2
%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-mode(compile).
main([Mode])->
    "1"=os:getenv("LOOM_PG8_FROZEN_TEST"),
    non_existing=code:which(mnesia),{error,bad_name}=code:lib_dir(mnesia),
    {error,_}=application:load(mnesia),
    Root=os:getenv("LOOM_PG8_ROOT"),
    ok=code:add_paths([filename:join([Root,"_build/default/lib",A,"ebin"])||A<-["epgsql","pooler","loom_store","loom_core"]]),
    [{ok,_}=application:ensure_all_started(A)||A<-[crypto,ssl,epgsql,pooler]],
    case Mode of
        "probe"->ok;
        "setup"->
            C=#{host=><<"127.0.0.1">>,port=>list_to_integer(os:getenv("LOOM_IMPORT_PORT")),
                database=>list_to_binary(os:getenv("LOOM_IMPORT_DATABASE")),username=><<"loom_migrator">>,
                password=>list_to_binary(os:getenv("LOOM_IMPORT_PASSWORD")),tls=>local},
            {ok,#{schema_version:=17}}=loom_pg_migrations:migrate(C),
            ok=loom_pg_migrations:grant_runtime(C,<<"loom_runtime">>)
    end,
    false=lists:keymember(mnesia,1,application:which_applications()),
    non_existing=code:which(mnesia),
    io:put_chars("Mnesia unavailable; offline SQL dependencies ready\n").
