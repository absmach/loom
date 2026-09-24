#!/usr/bin/env escript
%% Test-only transformer. Reads/writes backups, never opens a running database.
-mode(compile).
main([Mode,Source,Target]) ->
    F=fun(R,A)->{transform(Mode,R),A} end,
    {ok,ok}=mnesia:traverse_backup(Source,mnesia_backup,Target,mnesia_backup,F,ok).
transform("old-schema",{loom_scoped_schemas,I,9})->[{loom_scoped_schemas,I,8}];
transform("low-counter",{loom_scoped_counters,I,_})->[{loom_scoped_counters,I,0}];
transform("orphan-counter",{loom_scoped_counters,_,N})->[{loom_scoped_counters,<<"orphan">>,N}];
transform("missing-ready",{loom_workflow_index,{_,ready},_})->[];
transform("bad-layout",{schema,loom_scoped_records,P})->
    [{schema,loom_scoped_records,lists:keystore(attributes,1,P,{attributes,[key,bad,value]})}];
transform("bad-namespace",{loom_scoped_records,K,_,V})->[{loom_scoped_records,K,wrong,V}];
transform("unknown-logical",{loom_scoped_records,{I,_,K},_,V})->
    [{loom_scoped_records,{I,unsupported,K},{I,unsupported},V}];
transform("duplicate",R={restore_fixture_host_settings,_,_})->[R,R];
transform("executable",{restore_fixture_host_settings,K,_})->[{restore_fixture_host_settings,K,fun()->ok end}];
transform("types",R={restore_fixture_host_settings,unrelated_host_data,_})->
    [R,{restore_fixture_host_settings,archive_types,#{atom=>undefined,<<"atom">>=>null,
        tuple=>{ok,[1,-1,9007199254740991,1.25]}, bytes=><<0,255,128,0>>,
        unicode=><<206,187>>,big=>1 bsl 100, large=>binary:copy(<<"x">>,5*1024*1024)}}];
transform(_,R)->[R].
