#!/usr/bin/env escript
%%! +S 2:2
%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-mode(compile).
main([Root])->
    ok=code:add_paths(filelib:wildcard(filename:join(Root,"_build/default/lib/*/ebin"))),
    lists:foreach(fun(M)->
        Path=filename:join([Root,"tools/postgres_import",atom_to_list(M)++".erl"]),
        {ok,M,B}=compile:file(Path,[binary,return_errors,warnings_as_errors]),
        {module,M}=code:load_binary(M,Path,B)
    end,[loom_pg_legacy_vocabulary,loom_pg_archive]),
    ok=loom_pg_archive:load_atoms(),
    Unknown= <<"fixture_atom_not_in_any_installed_vocabulary_91237">>,
    reject(fun()->binary_to_existing_atom(Unknown,utf8) end),
    try loom_pg_archive:decode([<<"a">>,Unknown]),error(accepted_unknown)
    catch throw:{stage,unsupported_archive_atom}->ok end,
    reject(fun()->binary_to_existing_atom(Unknown,utf8) end),
    Bad=[<<"m">>,[[<<"t">>,[[<<"i">>,1],[<<"i">>,2]]],[<<"t">>,[[<<"i">>,1],[<<"i">>,3]]]]],
    reject(fun()->loom_pg_archive:decode(Bad) end),
    reject(fun()->loom_pg_archive:envelope(binary:copy(<<"[">>,151)) end),
    <<0,255,206,187>>=loom_pg_archive:decode([<<"b">>,base64:encode(<<0,255,206,187>>)]),
    'Elixir.DashboardHost.Policy'=loom_pg_archive:decode([<<"a">>,<<"Elixir.DashboardHost.Policy">>]),
    false=code:is_loaded('Elixir.DashboardHost.Policy'),
    false=lists:keymember(mnesia,1,application:which_applications()),
    io:format("Projection codec rejects new atoms, duplicate keys and excessive depth; opaque bytes and fixed identities preserved without host/Mnesia startup~n").
reject(F)->try F(),throw(accepted) catch error:_->ok end.
