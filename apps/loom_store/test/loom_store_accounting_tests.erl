%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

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

%% An uncertain attempt inspection found safe to repeat is settled. The frozen
%% schema-5 projection cannot see that; a start re-saves such rows instead.
certified_test() ->
    Certified=#{capacity=>#{reserved=>true},intent=>#{},
        reconciliation=>#{status=>checked,outcome=>safely_retryable},
        operation_result=>#{outcome=>safely_retryable,output=>#{},receipt_ref=><<"r">>}},
    E=#execution{id= <<"c">>,project_id= <<"w">>,status=uncertain,result=Certified},
    ?assertNot(loom_store_accounting:held(E)),
    %% Rechecked: the earlier certificate stays until a new outcome replaces it.
    ?assertNot(loom_store_accounting:held(E#execution{result=Certified#{
        reconciliation=>#{status=>checking,outcome=>safely_retryable}}})),
    %% A recheck that found the effect uncertain again holds the slot again.
    ?assert(loom_store_accounting:held(E#execution{result=Certified#{
        reconciliation=>#{status=>checked,outcome=>uncertain},
        operation_result=>#{outcome=>uncertain,output=>#{}}}})),
    %% Without a receipt the outcome is no certificate.
    ?assert(loom_store_accounting:held(E#execution{result=Certified#{
        operation_result=>#{outcome=>safely_retryable,output=>#{}}}})).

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
