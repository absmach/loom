-module(loom_objective_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

parses_objective_document_test() ->
    {ok, Document} = loom_objective:parse(valid_document()),
    ?assertEqual(<<"Ship the planner.">>, Document#objective_document.objective),
    ?assertEqual([<<"Use OTP only">>, <<"Keep parsing deterministic">>], Document#objective_document.constraints),
    ?assertEqual([<<"No web UI">>], Document#objective_document.non_goals),
    ?assertEqual([<<"Parse documents">>, <<"Build a task DAG">>], Document#objective_document.suggested_decomposition),
    ?assertEqual(<<"platform-team">>, Document#objective_document.requested_by),
    ?assertEqual(trusted, Document#objective_document.autonomy_level).

defaults_to_supervised_test() ->
    Markdown = binary:replace(valid_document(), <<"## Autonomy Level\nTrusted\n">>, <<>>, []),
    {ok, Document} = loom_objective:parse(Markdown),
    ?assertEqual(supervised, Document#objective_document.autonomy_level).

reports_missing_sections_test() ->
    {error, {missing_sections, Missing}} = loom_objective:parse(<<"## Objective\nDo a thing\n">>),
    ?assert(lists:member(constraints, Missing)),
    ?assert(lists:member(requested_by, Missing)).

rejects_invalid_autonomy_test() ->
    Markdown = binary:replace(valid_document(), <<"Trusted">>, <<"Unbounded">>, []),
    ?assertEqual({error, {invalid_autonomy_level, <<"unbounded">>}}, loom_objective:parse(Markdown)).

valid_document() ->
    <<"# Loom Objective Document\n\n"
      "## Objective Statement\nShip the planner.\n\n"
      "## Constraints\n- Use OTP only\n- Keep parsing deterministic\n\n"
      "## Non-goals\n- No web UI\n\n"
      "## Suggested decomposition\n1. Parse documents\n2. Build a task DAG\n\n"
      "## Acceptance Criteria\n- A valid DAG is materialized\n\n"
      "## Requested By\nplatform-team\n\n"
      "## Autonomy Level\nTrusted\n">>.
