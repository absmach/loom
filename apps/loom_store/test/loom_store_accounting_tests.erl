-module(loom_store_accounting_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").
-export([cases/0]).

semantics_test() ->
    lists:foreach(fun({E,Charge,Held})->
        ?assertEqual(Charge,loom_store_accounting:charge(E)),
        ?assertEqual(Held,loom_store_accounting:held(E)),
        {ok,B}=loom_pg_codec:encode(E),
        Minimal=loom_pg_accounting_v5:projection(B),
        ?assertEqual(Charge,loom_store_accounting:charge(Minimal)),
        ?assertEqual(Held,loom_store_accounting:held(Minimal)),
        ?assertEqual(loom_store_accounting:correction_refs(E),loom_store_accounting:correction_refs(Minimal))
    end,cases()).

unknown_host_atom_test() ->
    E=#execution{id= <<"e">>,project_id= <<"w">>,result=#{host_extension=>fixture_atom}},
    {ok,B}=loom_pg_codec:encode(E),
    Name= <<"unloaded_host_atom_loom_accounting_v5_193719">>,
    Other=binary:replace(B,<<"fixture_atom">>,Name),
    ?assertError(badarg,binary_to_existing_atom(Name,utf8)),
    ?assertEqual(unknown,loom_store_accounting:charge(loom_pg_accounting_v5:projection(Other))),
    ?assertError(badarg,binary_to_existing_atom(Name,utf8)).

cases() ->
    Rows=[{running,#{},unknown,true}, {queued,#{},unknown,true},
        {completed,#{},unknown,false}, {uncertain,#{},unknown,true},
        {uncertain,#{capacity=>#{reserved=>true}},0,false},
        {uncertain,#{capacity=>#{reserved=>true},intent=>#{}},unknown,true},
        {running,#{capacity=>#{reserved=>false}},0,false},
        {completed,#{capacity=>#{reserved=>true}},0,false},
        {running,#{budget=>#{reason=>admitted,reserved_microunits=>17}},17,true},
        {completed,#{budget=>#{reason=>admitted,reserved_microunits=>17}},17,false},
        {completed,#{budget=>#{reason=>admitted,reserved_microunits=>17},capacity=>#{reserved=>true}},0,false},
        {running,#{budget=>#{reason=>instance_budget_exhausted,reserved_microunits=>17},budget_usage=>9},0,true},
        {failed,#{budget_usage=>9},9,false},
        {cancelled,#{budget_usage=>0},0,false},
        {superseded,#{budget_usage=>9,budget_corrections=>[
            #{usage_microunits=>12,receipt_ref=><<"earlier">>},
            #{usage_microunits=>7,receipt_ref=><<0,255>>}]},7,false},
        {uncertain,#{budget_usage=>3,intent=>#{}},3,true}],
    [{#execution{id=integer_to_binary(N),project_id= <<"w">>,status=S,result=R},C,H}
        ||{{S,R,C,H},N}<-lists:zip(Rows,lists:seq(1,length(Rows)))].
