#!/usr/bin/env escript
%% Test-only independent decoder. Never installed in a runtime package.
-mode(compile).
main([Source,Bundle]) ->
    {ok,Bytes}=file:read_file(filename:join(Bundle,"manifest.json")),
    M=json:decode(Bytes),
    Rows=lists:append([begin
        {ok,B}=file:read_file(filename:join(Bundle,binary_to_list(maps:get(<<"name">>,C)))),
        [json:decode(L) || L<-binary:split(B,<<"\n">>,[global]),L=/= <<>>]
    end || C<-maps:get(<<"chunks">>,M)]),
    Tables=maps:from_list([{maps:get(<<"name">>,T),T}||T<-maps:get(<<"tables">>,M)]),
    F=fun
        ({schema,T,Props},Acc)->
            Meta=maps:get(atom_to_binary(T,utf8),Tables),
            Props=decode(maps:get(<<"definition">>,Meta)),{[],Acc};
        (Row,{[[<<"loom-legacy-term-v1">>,Encoded]|Rest],N})->
            Row=decode(Encoded),{[],{Rest,N+1}}
    end,
    {ok,{[],Count}}=mnesia:traverse_backup(Source,mnesia_backup,unused,read_only,F,{Rows,0}),
    io:format("Exact backup round trip: ~b rows and all schema definitions~n",[Count]).
decode([<<"a">>,B])->binary_to_existing_atom(B,utf8);
decode([<<"b">>,B])->base64:decode(B);
decode([<<"i">>,N])->N;
decode([<<"z">>,B])->binary_to_integer(B);
decode([<<"f">>,B])->binary_to_float(B);
decode([<<"t">>,L])->list_to_tuple([decode(V)||V<-L]);
decode([<<"l">>,L])->[decode(V)||V<-L];
decode([<<"m">>,L])->maps:from_list([decode(V)||V<-L]).
