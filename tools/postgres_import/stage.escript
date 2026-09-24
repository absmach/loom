#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).
-include_lib("kernel/include/file.hrl").
main(Args)->
    try
        Tool=filename:dirname(filename:absname(escript:script_name())),
        Root=filename:dirname(filename:dirname(Tool)),
        Build=case os:getenv("LOOM_IMPORT_BUILD_PATH") of false->filename:join(Root,"_build/default/lib");P->P end,
        ok=code:add_paths(filelib:wildcard(filename:join(Build,"*/ebin"))),
        {ok,loom_pg_stage,Binary}=compile:file(filename:join(Tool,"loom_pg_stage.erl"),[binary,return_errors,warnings_as_errors]),
        {module,loom_pg_stage}=code:load_binary(loom_pg_stage,filename:join(Tool,"loom_pg_stage.erl"),Binary),
        %% Driver crash reports may contain statement parameters. The tool emits
        %% only its own sanitized result; never forward native process reports.
        ok=logger:set_primary_config(level,emergency),
        {ok,_}=application:ensure_all_started(loom_store),
        false=mnesia:system_info(is_running)=:=yes,
        Config=config(),
        Result=case Args of
            ["install"]->loom_pg_stage:install(Config);
            ["register",Id,Path,Hash]->loom_pg_stage:register(Config,list_to_binary(Id),read(Path,8388608),list_to_binary(Hash));
            ["chunk",Id,N,Path]->loom_pg_stage:chunk(Config,list_to_binary(Id),list_to_integer(N),read(Path,67108864));
            ["status",Id]->loom_pg_stage:status(Config,list_to_binary(Id));
            _->{error,invalid_arguments}
        end,
        case Result of
            {ok,Value}->io:put_chars([json:encode(Value),"\n"]);
            {error,Code}->io:put_chars(standard_error,[json:encode(#{error=>atom_to_binary(Code,utf8)}),"\n"]),halt(1)
        end
    catch _:_ ->io:put_chars(standard_error,"{\"error\":\"invalid_configuration_or_input\"}\n"),halt(1) end.
config()->
    TLS=case os:getenv("LOOM_IMPORT_TLS","verify") of "verify"->verify;"local"->local end,
    Base=#{host=>env("LOOM_IMPORT_HOST"),port=>list_to_integer(os:getenv("LOOM_IMPORT_PORT","5432")),
      database=>env("LOOM_IMPORT_DATABASE"),username=>env("LOOM_IMPORT_USERNAME"),
      password=>fun()->env("LOOM_IMPORT_PASSWORD") end,tls=>TLS,
      transaction_timeout_ms=>120000,statement_timeout_ms=>60000,lock_timeout_ms=>5000},
    case os:getenv("LOOM_IMPORT_CA") of false->Base;Path->Base#{cacertfile=>Path} end.
env(Name)->list_to_binary(os:getenv(Name)).
read(Path,Max)->
    {ok,#file_info{type=regular,size=Size}}=file:read_link_info(Path),true=Size=<Max,
    {ok,F}=file:open(Path,[read,binary,raw]),
    try {ok,B}=file:read(F,Max+1),true=byte_size(B)=<Max,B after file:close(F) end.
