%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Read-only authoring discovery. Module/options/policy configuration never leave
%% the instance. Every page rechecks the collection and individual operation.
-module(loom_authoring).
-export([catalogue/2, workflow/3]).

workflow(Instance, Context, Definition) -> loom_api:call(fun() ->
    case {loom_protocol:validate(context, Context), loom_protocol:validate(definition, Definition)} of
        {{ok, _}, {ok, _}} ->
            O = loom_instance:options(Instance),
            loom_authorization:check(O, observe_workflow_definition, Context,
                #{instance_id => maps:get(instance_id, O), scope => maps:get(scope, Context),
                  name => maps:get(name, Definition), definition_version => maps:get(definition_version, Definition)});
        {{error, _} = E, _} -> E;
        {_, E} -> E
    end
end).

catalogue(Instance, Context) -> loom_api:call(fun() ->
    case loom_protocol:validate(context, Context) of
        {ok, _} ->
            O = loom_instance:options(Instance),
            R = #{instance_id => maps:get(instance_id, O), scope => maps:get(scope, Context)},
            case loom_authorization:check(O, observe_authoring, Context, R) of
                ok ->
                    Entries = [public(Name, Version, E) || {{Name, Version}, E} <-
                        lists:sort(maps:to_list(loom_operations:all(O))),
                        ok =:= loom_authorization:check(O, observe_operation, Context,
                            R#{operation => Name, operation_version => Version})],
                    case loom_authorization:check(O, observe_authoring, Context, R) of
                        ok -> {ok, #{schema_version => 1, entries => Entries}};
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end
end).

public(Name, Version, E) ->
    (maps:with([contract], E))#{operation => Name, version => Version, effect => maps:get(effect, E),
      dispatch => maps:get(dispatch, E, execute),
      reserve_microunits => maps:get(reserve_microunits, E, 0),
      automatic_retry => loom_retry:eligible(E)}.
