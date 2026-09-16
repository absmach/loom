-module(loom_tui_tests).

-include_lib("eunit/include/eunit.hrl").

-export([overview/0, status/1, task/1, approve/2, cancel/3, resolve/3]).

acceptance_attention_opens_project_and_confirms_current_round_test() ->
    State = loom_tui:new(?MODULE, #{attention => [#{project_id => <<"p">>, type => objective_acceptance}]}),
    {effect, refresh, Opened} = loom_tui:update(State, $\n),
    ?assertMatch(#{view := {project, <<"p">>}}, Opened),
    ProjectState = Opened#{data => #{project => #{id => <<"p">>, available_actions => [retry, abandon],
        acceptance => #{status => escalated, round => 2, reason => <<"Evidence missing">>}}}},
    {continue, Confirming} = loom_tui:update(ProjectState, $t),
    ?assertMatch(#{confirm := {acceptance_action, retry, <<"p">>, 2}}, Confirming),
    Output = loom_tui:render(Confirming, 100, 30),
    ?assertNotEqual(nomatch, binary:match(Output, <<"Evidence missing">>)),
    {effect, {acceptance_action, retry, <<"p">>, 2}, _} = loom_tui:update(Confirming, $y).

overview_snapshot_renders_operator_sections_test() ->
    {ok, Output} = loom_tui:snapshot(?MODULE),
    ?assert(binary:match(Output, <<"Loom TUI">>) =/= nomatch),
    ?assert(binary:match(Output, <<"NEEDS ATTENTION">>) =/= nomatch),
    ?assert(binary:match(Output, <<"PROJECTS">>) =/= nomatch),
    ?assert(binary:match(Output, <<"ACTIVE EXECUTIONS">>) =/= nomatch),
    ?assert(binary:match(Output, <<"RECENT ACTIVITY">>) =/= nomatch).

render_strips_terminal_control_sequences_test() ->
    {ok, Data} = overview(),
    State = loom_tui:new(?MODULE, Data),
    Output = loom_tui:render(State, 80, 30),
    ?assertEqual(nomatch, binary:match(Output, <<27>>)),
    ?assert(binary:match(Output, <<"danger">>) =/= nomatch).

navigates_from_overview_to_task_and_back_test() ->
    {ok, Data} = overview(),
    State0 = loom_tui:new(?MODULE, Data),
    {effect, refresh, State1} = loom_tui:update(State0, $\n),
    State2 = loom_tui:refresh(State1),
    ?assertMatch(#{view := {task, <<"project-1/root">>}}, State2),
    {effect, refresh, State3} = loom_tui:update(State2, $b),
    State4 = loom_tui:refresh(State3),
    ?assertMatch(#{view := {project, <<"project-1">>}}, State4).

long_unicode_title_renders_and_truncates_test() ->
    {ok, Data} = overview(),
    Title = unicode:characters_to_binary([16#2713, $ , 16#03BB | lists:duplicate(100, $x)]),
    [Attention] = maps:get(attention, Data),
    State = loom_tui:new(?MODULE, Data#{attention => [Attention#{title => Title}]}),
    Output = loom_tui:render(State, 60, 30),
    ?assert(is_list(unicode:characters_to_list(Output))),
    ?assertNotEqual(nomatch, binary:match(Output, unicode:characters_to_binary([16#2713]))),
    ?assertNotEqual(nomatch, binary:match(Output, unicode:characters_to_binary([16#2026]))),
    lists:foreach(fun(Line) ->
        ?assert(length(unicode:characters_to_list(Line)) =< 60)
    end, binary:split(Output, <<"\n">>, [global])).

actions_require_confirmation_test() ->
    {ok, TaskData} = task(<<"project-1/root">>),
    State0 = (loom_tui:new(?MODULE, TaskData))#{view => {task, <<"project-1/root">>}},
    {continue, State1} = loom_tui:update(State0, $a),
    ?assertMatch(#{confirm := {action, approve, <<"project-1/root">>}}, State1),
    {effect, {action, approve, <<"project-1/root">>}, _State2} = loom_tui:update(State1, $y).

overview() ->
    {ok, #{
        system => #{status => healthy},
        capacity => #{active_count => 1, max_workers => 4, queued => 2},
        attention => [#{
            severity => warning, project_id => <<"project-1">>, task_id => <<"project-1/root">>,
            title => <<27, "[31mdanger">>, message => <<"Merge approval required">>
        }],
        projects => [#{
            id => <<"project-1">>, status => active, progress => 50, completed_count => 1,
            task_count => 2, state_counts => #{running => 1, completed => 1}
        }],
        executions => [#{
            id => <<"exec-1">>, task_id => <<"project-1/worker">>, status => running,
            adapter => opencode, attempt => 1, location => #{node => loom@local, os_pid => 42},
            started_at => erlang:system_time(millisecond) - 5000
        }],
        events => [#{type => task_started, task_id => <<"project-1/worker">>, at => erlang:system_time(second)}]
    }}.

status(<<"project-1">>) ->
    {ok, #{
        project => #{
            id => <<"project-1">>, status => active, progress => 50, requested_by => <<"alice">>,
            autonomy_level => supervised, objective => #{objective => <<"Ship the feature">>}
        },
        tasks => [#{
            id => <<"project-1/root">>, status => completed, dependencies => [],
            waiting_reason => #{kind => awaiting_merge_approval}
        }],
        capacity => #{active_count => 0, max_workers => 4, queued => 0}
    }}.

task(TaskId) ->
    {ok, #{
        task => #{
            id => TaskId, project_id => <<"project-1">>, title => <<"Root task">>, status => completed,
            retry_policy => #{attempts => 0, max_attempts => 3}, available_actions => [approve],
            waiting_reason => #{kind => awaiting_merge_approval}, priority => normal
        },
        executions => [#{id => <<"exec-1">>, status => completed, output => <<"tests passed\n">>}],
        capacity => #{active_count => 0, max_workers => 4, queued => 0}
    }}.

approve(TaskId, Actor) -> {ok, #{task_id => TaskId, actor => Actor}}.
cancel(TaskId, Actor, Reason) -> {ok, #{task_id => TaskId, actor => Actor, reason => Reason}}.
resolve(TaskId, Resolution, Actor) -> {ok, #{task_id => TaskId, resolution => Resolution, actor => Actor}}.
