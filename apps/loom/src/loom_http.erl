%% Loopback development API. Remote exposure and identity belong to the
%% authenticated deployment boundary, which is not implemented by this listener.
-module(loom_http).
-behaviour(gen_server).
-export([start_link/1, init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, init/2]).

start_link(Options) -> gen_server:start_link(?MODULE, Options, []).
init(Options) ->
    process_flag(trap_exit, true),
    Dispatch = cowboy_router:compile([{'_', [
        {"/health", ?MODULE, health},
        {"/v1/jobs", ?MODULE, jobs},
        {"/v1/jobs/:id", ?MODULE, job}
    ]}]),
    case cowboy:start_clear(loom_http_listener,
            #{socket_opts => [{ip, {127,0,0,1}}, {port, maps:get(port, Options, 8080)}]},
            #{env => #{dispatch => Dispatch}}) of
        {ok, Listener} -> {ok, #{monitor => monitor(process, Listener)}};
        {error, Reason} -> {stop, Reason}
    end.
handle_call(_, _, State) -> {reply, {error, unknown_call}, State}.
handle_cast(_, State) -> {noreply, State}.
handle_info({'DOWN', Ref, process, _, Reason}, #{monitor := Ref} = State) ->
    {stop, {listener_stopped, Reason}, State};
handle_info(_, State) -> {noreply, State}.
terminate(_, _) -> cowboy:stop_listener(loom_http_listener).

init(Req, Route) ->
    {Status, Body, Req1} = dispatch(cowboy_req:method(Req), Route, Req),
    Reply = cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>},
        json:encode(json_value(Body)), Req1),
    {ok, Reply, Route}.

dispatch(<<"GET">>, health, Req) -> {200, #{status => ok}, Req};
dispatch(<<"POST">>, jobs, Req) ->
    case cowboy_req:parse_header(<<"content-type">>, Req) of
        {<<"application">>, <<"json">>, _} ->
            case cowboy_req:read_body(Req, #{length => 1048576, period => 5000}) of
                {ok, Body, Req1} when byte_size(Body) =< 1048576 ->
                    respond(loom_api:submit(Body), 201, Req1);
                {_, _, Req1} -> {413, #{error => plan_too_large}, Req1}
            end;
        _ -> {415, #{error => expected_application_json}, Req}
    end;
dispatch(<<"GET">>, jobs, Req) -> respond(loom_api:projects(), 200, Req);
dispatch(<<"GET">>, job, Req) -> respond(loom_api:status(cowboy_req:binding(id, Req)), 200, Req);
dispatch(_, _, Req) -> {405, #{error => method_not_allowed}, Req}.

respond({ok, Value}, Status, Req) -> {Status, Value, Req};
respond({error, project_not_found}, _, Req) -> {404, #{error => project_not_found}, Req};
respond({error, plan_identity_conflict}, _, Req) -> {409, #{error => plan_identity_conflict}, Req};
respond({error, Reason}, _, Req) -> {400, #{error => Reason}, Req}.

json_value(Map) when is_map(Map) -> maps:map(fun(_, V) -> json_value(V) end, Map);
json_value(List) when is_list(List) -> [json_value(V) || V <- List];
json_value(undefined) -> null;
json_value(Value) when is_tuple(Value); is_pid(Value); is_reference(Value); is_function(Value) ->
    iolist_to_binary(io_lib:format("~p", [Value]));
json_value(Value) -> Value.
