#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).
main([Source,Bundle,Output])->
    "1"=os:getenv("LOOM_PG_STAGING_TEST"),
    Root=filename:dirname(filename:dirname(filename:dirname(filename:absname(escript:script_name())))),
    {ok,{Keys,Contexts}}=mnesia:traverse_backup(Source,mnesia_backup,unused,read_only,fun
        ({restore_fixture_host_settings,receipt_key,K}, {Ks,Cs})->{[],{[K|Ks],Cs}};
        ({loom_scoped_records,{_,projects,_},_,P}, {Ks,Cs})->
            W=maps:get(workflow,element(6,P)),{[],{Ks,[maps:get(context,W)|Cs]}};
        (_,A)->{[],A}
    end,{[],[]}),
    [Key]=Keys,KeyPath=filename:join(filename:dirname(Output),"receipt.key"),
    ok=file:write_file(KeyPath,Key),ok=file:change_mode(KeyPath,8#600),
    {ok,Seal}=file:read_file(filename:join(Bundle,"manifest.sha256")),
    Files=["policy.ex","operation.ex","remote_operation.ex","repair_operation.ex","artifacts.ex"],
    Bs=[begin {ok,B}=file:read_file(filename:join([Root,"examples/dashboard_host/lib/dashboard_host",F])),B end||F<-Files],
    A=#{format=><<"dashboard-pg5-authority-v1">>,manifest_sha256=>Seal,
        policy_sha256=>hash(Bs),receipt_key_file=>list_to_binary(KeyPath),receipt_key_sha256=>hash(Key),
        contexts=>lists:usort(Contexts),expires_at_unix_ms=>erlang:system_time(millisecond)+3600000,
        external_state=>[],source_writers_stopped=>true,target_admission_closed=>true},
    Bytes=iolist_to_binary(json:encode(A)),ok=file:write_file(Output,Bytes),ok=file:change_mode(Output,8#600),
    io:format("~s~n",[hash(Bytes)]).
hash(B)->binary:encode_hex(crypto:hash(sha256,B),lowercase).
