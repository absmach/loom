#!/usr/bin/env escript
%%! +S 2:2
%% Test-only rich source rows. Never opens Mnesia or contacts a deployment.
-mode(compile).
main([Source,Target])->
    F=fun
        (R={loom_scoped_records,{I,projects,_},_,_},false)->{[R|records(I)],true};
        (R,A)->{[R],A}
    end,
    {ok,true}=mnesia:traverse_backup(Source,mnesia_backup,Target,mnesia_backup,F,false);
main([Mode,Source,Target])->
    F=fun
        ({loom_scoped_records,{I,tasks,K},NS,V},A) when Mode=:="orphan"->
            {[{loom_scoped_records,{I,tasks,K},NS,setelement(3,V,<<"missing-workflow">>)}],A};
        ({loom_scoped_records,{I,projects,K},NS,V},A) when Mode=:="unknown";Mode=:="oversize"->
            Context=element(6,V),
            New=case Mode of
                "unknown"->Context#{fixture_custom_host_atom_91237=>true};
                "oversize"->Context#{output=>binary:copy(<<"x">>,5*1024*1024)}
            end,
            {[{loom_scoped_records,{I,projects,K},NS,setelement(6,V,New)}],A};
        (R,A)->{[R],A}
    end,
    {ok,ok}=mnesia:traverse_backup(Source,mnesia_backup,Target,mnesia_backup,F,ok).
records(I)->
    W= <<0,"projection-",206,187>>,T= <<0,"projection-task">>,A= <<0,"projection-attempt">>,
    Scope=#{<<"tenant">>=><<"projection">>},
    Huge=binary:copy(<<"x">>,1100000),
    R=#{input=>Huge,output=>Huge,intent=>Huge,budget=>#{reserved_microunits=>9,reason=>admitted},
        capacity=>#{reserved=>true},budget_usage=>9,budget_corrections=>[#{usage_microunits=>7,receipt_ref=><<"correction-ref">>}]},
    Values=[
        {projects,{project,W,<<"fixture">>,suspended,1,#{workflow=>#{context=>#{scope=>Scope},
            definition=>#{name=><<"projection">>},revision=>3,created_at=>1,
            commands=>#{<<"receipt",0>>=>#{digest=><<255,0,128>>,revision=>3}},
            retry_schedule=>#{status=>scheduled,not_before_unix_ms=>12345}}}}},
        {tasks,{task,T,W,<<"history">>,[],normal,undefined,#{},
            [#{attempt_id=>A,output=>binary:copy(<<"h">>,2048)}||_<-lists:seq(1,2100)],uncertain,<<"fixture">>}},
        {executions,{execution,A,W,T,2,uncertain,1,2,3,undefined,undefined,<<>>,R}},
        {notifications,{notification,<<"notification">>,W,T,completed,<<"recipient">>,pending,#{},#{},1}},
        {cost_ledger,{cost_ledger_entry,<<"cost">>,#{project_id=>W,cost=>7}}},
        {activity,{activity,A,#{next_sequence=>2,entries=>[],attempt_report=>#{revision=>1}}}},
        {bulk_commands,{bulk_command,<<"bulk">>,#{scope=>Scope,actor_id=><<"actor">>,digest=><<0,255>>}}},
        {capacity_controls,{capacity_control,{projection,<<"control">>},#{limit=>2}}},
        {workflow_schedules,{workflow_schedule,{Scope,<<"schedule">>},#{revision=>2,enabled=>false,next_due=>123456}}},
        {schedule_commands,{schedule_command,{Scope,<<"command">>},#{revision=>2,digest=><<0,255>>}}},
        {schedule_occurrences,{schedule_occurrence,{{Scope,<<"schedule">>},1},#{workflow_id=>W}}}
    ],
    [{loom_scoped_records,{I,K,element(2,V)},{I,K},V}||{K,V}<-Values].
