%% Compatibility reader for pre-extraction generic workflow tuples. Coding
%% instances belong to Loom Code and are deliberately not accepted here.
-module(loom_store_legacy).
-include("loom_store.hrl").
-export([record/2]).
record(project, R) when tuple_size(R) =:= 9, is_map(element(8, R)), is_map_key(workflow, element(8, R)) ->
    #project{id = element(2, R), requested_by = element(4, R), status = element(6, R), created_at = element(7, R), planning_context = element(8, R)};
record(task, R) when tuple_size(R) =:= 23 ->
    #task{id = element(2, R), project_id = element(3, R), title = element(4, R), dependencies = element(7, R), priority = element(8, R), worker_type = element(10, R), retry_policy = element(12, R), execution_history = element(16, R), status = element(21, R), requested_by = element(22, R)};
record(execution, R) when tuple_size(R) =:= 28 ->
    #execution{id = element(2, R), project_id = element(3, R), task_id = element(4, R), attempt = element(5, R), status = element(6, R), queued_at = element(11, R), started_at = element(12, R), heartbeat_at = element(13, R), finished_at = element(14, R), duration_ms = element(15, R), output = element(25, R), result = element(28, R)};
record(_, R) -> R.
