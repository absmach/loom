-module(loom_objective).

-include_lib("loom_store/include/loom_store.hrl").

-export([parse/1, to_map/1]).

parse(Markdown) when is_binary(Markdown); is_list(Markdown) ->
    Raw = unicode:characters_to_binary(Markdown),
    Sections = parse_lines(string:split(Raw, <<"\n">>, all), undefined, #{}),
    case build_document(Sections, Raw) of
        {ok, Document} -> validate(Document);
        Error -> Error
    end.

to_map(Document = #objective_document{}) ->
    #{
        objective => Document#objective_document.objective,
        constraints => Document#objective_document.constraints,
        non_goals => Document#objective_document.non_goals,
        suggested_decomposition => Document#objective_document.suggested_decomposition,
        acceptance_criteria => Document#objective_document.acceptance_criteria,
        requested_by => Document#objective_document.requested_by,
        autonomy_level => Document#objective_document.autonomy_level,
        raw => Document#objective_document.raw,
        clarifications => Document#objective_document.clarifications
    }.

parse_lines([], _Current, Sections) ->
    Sections;
parse_lines([Line | Rest], Current, Sections) ->
    case heading(Line) of
        none ->
            Sections1 = append_line(Current, Line, Sections),
            parse_lines(Rest, Current, Sections1);
        unknown ->
            parse_lines(Rest, undefined, Sections);
        Section ->
            parse_lines(Rest, Section, ensure_section(Section, Sections))
    end.

ensure_section(Section, Sections) ->
    case maps:is_key(Section, Sections) of
        true -> Sections;
        false -> maps:put(Section, [], Sections)
    end.

heading(Line) ->
    Trimmed = string:trim(Line),
    case re:run(Trimmed, <<"^#{1,6}\\s+(.+?)\\s*$">>, [{capture, [1], binary}]) of
        {match, [Name]} -> normalize_heading(Name);
        nomatch -> none
    end.

normalize_heading(Name) ->
    Normalized0 = string:lowercase(string:trim(Name)),
    Normalized = re:replace(Normalized0, <<"[-_]">>, <<" ">>, [global, {return, binary}]),
    case re:replace(Normalized, <<"\\s+">>, <<" ">>, [global, {return, binary}]) of
        <<"objective">> -> objective;
        <<"objective statement">> -> objective;
        <<"constraints">> -> constraints;
        <<"non goals">> -> non_goals;
        <<"suggested decomposition">> -> suggested_decomposition;
        <<"acceptance criteria">> -> acceptance_criteria;
        <<"requested by">> -> requested_by;
        <<"autonomy level">> -> autonomy_level;
        _ -> unknown
    end.

append_line(undefined, _Line, Sections) ->
    Sections;
append_line(Current, Line, Sections) ->
    maps:update_with(Current, fun(Lines) -> Lines ++ [Line] end, [Line], Sections).

build_document(Sections, Raw) ->
    case parse_autonomy(scalar(autonomy_level, Sections)) of
        {ok, Autonomy} ->
            {ok, #objective_document{
                objective = scalar(objective, Sections),
                constraints = list_section(constraints, Sections),
                non_goals = list_section(non_goals, Sections),
                suggested_decomposition = list_section(suggested_decomposition, Sections),
                acceptance_criteria = list_section(acceptance_criteria, Sections),
                requested_by = scalar(requested_by, Sections),
                autonomy_level = Autonomy,
                raw = Raw
            }};
        Error -> Error
    end.

scalar(Name, Sections) ->
    Lines = maps:get(Name, Sections, []),
    string:trim(iolist_to_binary(lists:join(<<"\n">>, [string:trim(Line) || Line <- Lines]))).

list_section(Name, Sections) ->
    Lines = maps:get(Name, Sections, []),
    [Item || Line <- Lines, Item <- [list_item(Line)], Item =/= <<>>].

list_item(Line) ->
    Trimmed = string:trim(Line),
    re:replace(Trimmed, <<"^(?:[-*+]\\s+|[0-9]+[.)]\\s+)">>, <<>>, [{return, binary}]).

parse_autonomy(<<>>) -> {ok, supervised};
parse_autonomy(Value) ->
    case string:lowercase(string:trim(Value)) of
        <<"supervised">> -> {ok, supervised};
        <<"trusted">> -> {ok, trusted};
        Other -> {error, {invalid_autonomy_level, Other}}
    end.

validate(Document) ->
    Required = [
        {objective, Document#objective_document.objective},
        {constraints, Document#objective_document.constraints},
        {non_goals, Document#objective_document.non_goals},
        {acceptance_criteria, Document#objective_document.acceptance_criteria},
        {requested_by, Document#objective_document.requested_by}
    ],
    Missing = [Name || {Name, Value} <- Required, empty(Value)],
    case Missing of
        [] -> {ok, Document};
        _ -> {error, {missing_sections, Missing}}
    end.

empty(<<>>) -> true;
empty([]) -> true;
empty(_) -> false.
