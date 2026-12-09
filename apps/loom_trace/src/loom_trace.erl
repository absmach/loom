%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Optional OpenTelemetry API bridge shared by the engine and independent client.
%% No payloads, credentials, arbitrary attributes or baggage cross this boundary.
%% The host owns the optional SDK and its bounded batch exporter configuration.
-module(loom_trace).
-export([span/5, capture/0, valid/1, attach/2]).

span(false, _, _, _, Fun) -> Fun();
span(true, Parent, Name, Relation, Fun) ->
    Started = start(Parent, Name, Relation),
    %% Never catch/retry the operation itself: a tracing failure cannot duplicate it.
    try Fun() after finish(Started) end.

start(Parent, Name, Relation) ->
    try
        Previous = otel_ctx:get_current(),
        Base = parent(Parent, Previous),
        {Context, Links} = case Relation of
            link -> {#{}, [opentelemetry:link(otel_tracer:current_span_ctx(Base))]};
            parent -> {Base, []}
        end,
        Span = otel_tracer:start_span(Context, opentelemetry:get_tracer(loom), Name,
            #{kind => internal, links => Links}),
        Token = otel_ctx:attach(otel_tracer:set_current_span(Context, Span)),
        {Span, Token}
    catch _:_ -> disabled end.

finish(disabled) -> ok;
finish({Span, Token}) ->
    try otel_span:end_span(Span) catch _:_ -> ok
    after try otel_ctx:detach(Token) catch _:_ -> ok end end.

parent(Value, Previous) ->
    case valid(Value) of
        true ->
            <<"00-", Trace:32/binary, "-", Span:16/binary, "-", Flags:2/binary>> = Value,
            otel_tracer:set_current_span(#{}, otel_tracer:from_remote_span(
                binary_to_integer(Trace, 16), binary_to_integer(Span, 16), binary_to_integer(Flags, 16)));
        false -> Previous
    end.

capture() ->
    try
        Carrier = otel_propagator_trace_context:inject(otel_ctx:get_current(), #{},
            fun(K, V, Acc) -> Acc#{K => V} end, []),
        Value = maps:get(<<"traceparent">>, Carrier, undefined),
        case valid(Value) of true -> Value; false -> undefined end
    catch _:_ -> undefined end.

%% Version 00 only; future versions are ignored, never rejected as application data.
valid(<<"00-", Trace:32/binary, "-", Span:16/binary, "-", Flags:2/binary>>) ->
    hex(Trace) andalso hex(Span) andalso lists:member(Flags, [<<"00">>, <<"01">>])
        andalso Trace =/= <<"00000000000000000000000000000000">>
        andalso Span =/= <<"0000000000000000">>;
valid(_) -> false.
hex(B) -> lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
    binary_to_list(B)).

attach(Map, true) -> case capture() of undefined -> Map; Trace -> Map#{traceparent => Trace} end;
attach(Map, false) -> Map.
