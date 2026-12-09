%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Shared pure envelopes and bounded child-VM collection for SQL tests.
-module(loom_host_test_fixture).
-export([envelope/1, child_result/2]).

envelope(Id) ->
    Input = #{<<"id">> => Id}, {ok, Digest} = loom_protocol:digest(payload, #{schema_version => 1, value => Input}),
    #{schema_version => 1, instance_id => <<"host-test">>,
      scope => #{application => <<"host">>, tenant => <<"tenant">>, resource => <<"resource">>},
      workflow_id => Id, task_id => <<"task">>, attempt_id => <<"attempt">>, operation_id => Id,
      operation => <<"host.write">>, operation_version => <<"1">>, generation => 1,
      input => Input, input_digest => Digest, effect => idempotent_mutation,
      deadline_unix_ms => 4102444800000, max_output_bytes => 4096}.

child_result(Child, Output) -> receive
    {Child, {data, Bytes}} -> child_result(Child, <<Output/binary, Bytes/binary>>);
    {Child, {exit_status, Status}} -> {Status, Output}
after 60000 -> port_close(Child), error({child_timeout, Output}) end.
