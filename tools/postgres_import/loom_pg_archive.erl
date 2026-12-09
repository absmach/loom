%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Offline-only archive decoder. Never create atoms from archive content.
-module(loom_pg_archive).
-export([load_atoms/0, envelope/1, decode/1]).

load_atoms()->
    %% Read the trusted shipped module catalogues without loading applications:
    %% offline tools need their vocabulary, not a running engine application.
    %% No archive value chooses a module, and loading code invokes no callbacks.
    false=loom_pg_tx:active(),
    lists:foreach(fun(App)->
        Path=code:where_is_file(atom_to_list(App)++".app"),
        {ok,[{application,App,Properties}]}=file:consult(Path),
        [_|_]=Modules=proplists:get_value(modules,Properties),
        ok=code:ensure_modules_loaded(Modules)
    end,[loom_store,loom_core]),
    _=loom_pg_legacy_vocabulary:atoms(),ok.

envelope(B) when is_binary(B),byte_size(B)=<67108864 ->
    ok=nesting(B,0,false,false),
    [<<"loom-legacy-term-v1">>,[<<"t">>,[[<<"a">>,Table]|Fields]]]=json:decode(B),
    {Table,Fields}.
decode(T)->{V,_}=dec(T,0,4000000),V.
dec(_,D,N) when D>64;N<1->error(archive_limit);
dec([<<"b">>,B],_,N)->V=base64:decode(B),B=base64:encode(V),{V,N-1};
dec([<<"a">>,B],_,N)->
    try {binary_to_existing_atom(B,utf8),N-1}
    catch error:badarg->throw({stage,unsupported_archive_atom}) end;
dec([<<"i">>,V],_,N) when is_integer(V),V>= -9007199254740991,V=<9007199254740991->{V,N-1};
dec([<<"z">>,B],_,N) when is_binary(B),byte_size(B)=<1024->{binary_to_integer(B),N-1};
dec([<<"f">>,B],_,N) when is_binary(B),byte_size(B)=<32->{binary_to_float(B),N-1};
dec([Tag,L],D,N) when is_list(L)->
    {Vs,Left}=items(L,D+1,N-1),
    V=case Tag of
        <<"t">>->list_to_tuple(Vs);
        <<"l">>->Vs;
        <<"m">>->M=maps:from_list(Vs),true=map_size(M)=:=length(Vs),M
    end,{V,Left}.
items([],_,N)->{[],N};
items([H|T],D,N)->{A,N1}=dec(H,D,N),{B,N2}=items(T,D,N1),{[A|B],N2}.
nesting(<<>>,0,false,false)->ok;
nesting(_,D,_,_) when D>150;D<0->error(archive_limit);
nesting(<<_,T/binary>>,D,true,true)->nesting(T,D,true,false);
nesting(<<$\\,T/binary>>,D,true,false)->nesting(T,D,true,true);
nesting(<<$",T/binary>>,D,S,false)->nesting(T,D,not S,false);
nesting(<<C,T/binary>>,D,false,false) when C=:=$[;C=:=${->nesting(T,D+1,false,false);
nesting(<<C,T/binary>>,D,false,false) when C=:=$];C=:=$}->nesting(T,D-1,false,false);
nesting(<<_,T/binary>>,D,S,E)->nesting(T,D,S,E).
