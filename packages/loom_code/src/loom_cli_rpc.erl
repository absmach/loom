-module(loom_cli_rpc).

-behaviour(loom_cli_backend).
-define(DEFAULT_TIMEOUT, 30000).

-export([submit/1, status/1, approve/2, projects/0, overview/0, task/1, cancel/3, resolve/3,
         mcp_call/3, mcp_call/4, context_requests/1, answer/3,
         intakes/0, intake/1, answer_intake/4, cancel_intake/2,
         acceptance/1, resolve_acceptance/4]).

acceptance(Id) -> call(acceptance, [Id], ?DEFAULT_TIMEOUT).
resolve_acceptance(Id, Round, Action, Actor) ->
    call(resolve_acceptance, [Id, Round, Action, Actor], ?DEFAULT_TIMEOUT).

intakes() -> call(intakes, [], ?DEFAULT_TIMEOUT).
intake(Id) -> call(intake, [Id], ?DEFAULT_TIMEOUT).
answer_intake(Id, Round, Answer, Actor) -> call(answer_intake, [Id, Round, Answer, Actor], infinity).
cancel_intake(Id, Actor) -> call(cancel_intake, [Id, Actor], infinity).

mcp_call(Token, Name, Args) -> call(mcp_call, [Token, Name, Args], 10000).
mcp_call(ContextPid, Token, Name, Args) ->
    case ensure_distribution() of
        ok -> normalize_rpc(rpc:call(target_node(), loom_context, call_routed,
            [ContextPid, Token, Name, Args], 10000));
        {error, Reason} -> {error, {distribution_failed, Reason}}
    end.
context_requests(ProjectId) -> call(context_requests, [ProjectId], ?DEFAULT_TIMEOUT).
answer(Id, Answer, Actor) -> call(answer, [Id, Answer, Actor], ?DEFAULT_TIMEOUT).


submit(Markdown) ->
    call(submit, [Markdown], infinity).

status(ProjectId) ->
    call(status, [ProjectId], ?DEFAULT_TIMEOUT).

approve(TaskId, ApprovedBy) ->
    call(approve, [TaskId, ApprovedBy], infinity).

projects() ->
    call(projects, [], ?DEFAULT_TIMEOUT).

overview() ->
    call(overview, [], ?DEFAULT_TIMEOUT).

task(TaskId) ->
    call(task, [TaskId], ?DEFAULT_TIMEOUT).

cancel(TaskId, Actor, Reason) ->
    call(cancel, [TaskId, Actor, Reason], infinity).

resolve(TaskId, Resolution, Actor) ->
    call(resolve, [TaskId, Resolution, Actor], infinity).

call(Function, Arguments, Timeout) ->
    case ensure_distribution() of
        ok -> normalize_rpc(rpc:call(target_node(), loom_code_api, Function, Arguments, Timeout));
        {error, Reason} -> {error, {distribution_failed, Reason}}
    end.

ensure_distribution() when node() =/= nonode@nohost ->
    set_cookie();
ensure_distribution() ->
    ok = logger:set_primary_config(level, emergency),
    Name = list_to_atom("loom_cli_" ++ os:getpid()),
    case net_kernel:start([Name, shortnames]) of
        {ok, _Pid} -> set_cookie();
        {error, {already_started, _Pid}} -> set_cookie();
        {error, Reason} -> {error, Reason}
    end.

set_cookie() ->
    Cookie = list_to_atom(os:getenv("LOOM_COOKIE", "loom_cookie")),
    true = erlang:set_cookie(node(), Cookie),
    ok.

target_node() ->
    Default = "loom@" ++ short_hostname(),
    list_to_atom(os:getenv("LOOM_NODE", Default)).

short_hostname() ->
    {ok, Hostname} = inet:gethostname(),
    hd(string:split(Hostname, ".", all)).

normalize_rpc({badrpc, Reason}) ->
    {error, {service_unavailable, Reason}};
normalize_rpc(Result) ->
    Result.
