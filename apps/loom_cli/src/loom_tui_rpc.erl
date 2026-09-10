-module(loom_tui_rpc).

-behaviour(loom_tui_backend).

-export([overview/0, status/1, task/1, approve/2, cancel/3, resolve/3, resolve_acceptance/4]).

resolve_acceptance(ProjectId, Round, Action, Actor) ->
    loom_cli_rpc:resolve_acceptance(ProjectId, Round, Action, Actor).

overview() ->
    loom_cli_rpc:overview().

status(ProjectId) ->
    loom_cli_rpc:status(ProjectId).

task(TaskId) ->
    loom_cli_rpc:task(TaskId).

approve(TaskId, ApprovedBy) ->
    loom_cli_rpc:approve(TaskId, ApprovedBy).

cancel(TaskId, Actor, Reason) ->
    loom_cli_rpc:cancel(TaskId, Actor, Reason).

resolve(TaskId, Resolution, Actor) ->
    loom_cli_rpc:resolve(TaskId, Resolution, Actor).
