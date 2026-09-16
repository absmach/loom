-module(loom_code_notification_adapter_log_tests).

-include_lib("eunit/include/eunit.hrl").

format_includes_routing_and_summary_test() ->
    Notification = #{
        type => project_completed,
        project_id => <<"project-1">>,
        recipient => <<"platform-team">>,
        content => #{
            objective_summary => <<"Ship Loom">>,
            merged_branches => [#{
                source_branch => <<"loom/task-root">>,
                target_branch => <<"main">>,
                commit_sha => <<"abc123">>
            }],
            tasks => [#{
                id => <<"project-1/root">>,
                status => completed,
                execution_history => [#{}],
                validation_history => [#{}],
                review_history => [#{}]
            }],
            cost_and_time => #{
                elapsed_seconds => 12,
                cost => #{status => not_recorded, total => 0}
            },
            escalations => []
        }
    },
    Formatted = loom_code_notification_adapter_log:format(Notification),
    ?assert(binary:match(Formatted, <<"project_completed">>) =/= nomatch),
    ?assert(binary:match(Formatted, <<"project-1">>) =/= nomatch),
    ?assert(binary:match(Formatted, <<"platform-team">>) =/= nomatch),
    ?assert(binary:match(Formatted, <<"Ship Loom">>) =/= nomatch),
    ?assert(binary:match(Formatted, <<"loom/task-root -> main @ abc123">>) =/= nomatch),
    ?assert(binary:match(Formatted, <<"executions=1 validations=1 reviews=1">>) =/= nomatch),
    ?assert(binary:match(Formatted, <<"elapsed_seconds=12 cost_status=not_recorded">>) =/= nomatch).

notify_returns_delivery_metadata_test() ->
    Notification = #{
        type => escalated_for_human_review,
        project_id => <<"project-2">>,
        recipient => <<"owners">>,
        content => #{}
    },
    ?assertEqual({ok, #{adapter => log}}, loom_code_notification_adapter_log:notify(Notification, #{})).
