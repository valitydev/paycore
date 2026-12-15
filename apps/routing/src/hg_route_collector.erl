-module(hg_route_collector).

-include_lib("damsel/include/dmsl_domain_thrift.hrl").
-include_lib("damsel/include/dmsl_payproc_thrift.hrl").

-export([get_routes/4]).
-export([fill_prohibition/5]).

-callback fill(_Params, [hg_route:t()]) -> [hg_route:t()].
-callback fill([hg_route:t()]) -> [hg_route:t()].
-optional_callbacks([fill/1, fill/2]).

-type revision() :: hg_route:revision().
-type varset() :: map().
-type routing_rules() :: dmsl_domain_thrift:'RoutingRules'() | undefined.
-type computed_ruleset() :: dmsl_payproc_thrift:'ComputedRoutingRuleset'().
-type compute_ruleset() :: fun(
    (dmsl_domain_thrift:'RoutingRulesetRef'(), varset(), revision()) -> {ok, computed_ruleset()}
).
-type resolve_terminal() :: fun((hg_route:terminal_ref(), revision()) -> {ok, hg_route:provider_ref()}).
-type callbacks() :: #{
    compute_ruleset := compute_ruleset(),
    resolve_terminal := resolve_terminal()
}.

-type get_routes_result() :: #{
    routes := [hg_route:t()],
    error => get_routes_error()
}.

-type get_routes_error() :: {misconfiguration, _Reason}.

-export_type([revision/0]).
-export_type([varset/0]).
-export_type([routing_rules/0]).
-export_type([callbacks/0]).
-export_type([get_routes_error/0]).
-export_type([get_routes_result/0]).

-spec get_routes(revision(), varset(), routing_rules(), callbacks()) ->
    get_routes_result().
get_routes(_, _, undefined, _) ->
    #{routes => [], error => {misconfiguration, {payment_routing_rules, empty}}};
get_routes(Revision, VS, #domain_RoutingRules{policies = Policies}, Callbacks) ->
    try
        RuleSet = compute_rule_set(Policies, VS, Revision, Callbacks),
        #{routes => collect_routes(RuleSet, [], Revision, Callbacks)}
    catch
        throw:{misconfiguration, _Reason} = Error ->
            #{routes => [], error => Error}
    end.

%% Prohibitions forbid every terminal reachable from the ruleset, including those under
%% delegates. Priority, weight, pin and affinity don't matter there.
-spec fill_prohibition(revision(), varset(), routing_rules(), callbacks(), [hg_route:t()]) -> [hg_route:t()].
fill_prohibition(_Revision, _VS, undefined, _Callbacks, Routes) ->
    Routes;
fill_prohibition(Revision, VS, #domain_RoutingRules{prohibitions = Prohibitions}, Callbacks, Routes) ->
    RuleSet = compute_rule_set(Prohibitions, VS, Revision, Callbacks),
    apply_prohibition(collect_terminals(RuleSet, #{}), Routes).

compute_rule_set(RuleSetRef, VS, Revision, #{compute_ruleset := Compute}) ->
    {ok, RuleSet} = Compute(RuleSetRef, VS, Revision),
    RuleSet.

collect_routes(#payproc_ComputedRoutingRuleset{entries = Entries}, Chain, Revision, Callbacks) ->
    lists:flatmap(
        fun({Position, Entry}) -> collect_entry_routes(Position, Entry, Chain, Revision, Callbacks) end,
        lists:enumerate(Entries)
    ).

collect_entry_routes(
    _Position,
    #payproc_ComputedRoutingEntry{target = {terminal, TerminalRef}} = Entry,
    Chain,
    Revision,
    #{resolve_terminal := Resolve}
) ->
    #payproc_ComputedRoutingEntry{priority = Priority, weight = Weight, pin = Pin, affinity = Affinity} = Entry,
    {ok, ProviderRef} = Resolve(TerminalRef, Revision),
    Route = make_route(Revision, ProviderRef, TerminalRef, Weight, Priority, Pin, Affinity),
    [hg_route:set_chain(Chain, Route)];
collect_entry_routes(
    Position,
    #payproc_ComputedRoutingEntry{target = {ruleset, #payproc_ComputedRoutingTargetRuleset{} = Target}} = Entry,
    Chain,
    Revision,
    Callbacks
) ->
    #payproc_ComputedRoutingEntry{priority = Priority, weight = Weight, pin = Pin, description = Description} = Entry,
    #payproc_ComputedRoutingTargetRuleset{ref = RuleSetRef, ruleset = RuleSet} = Target,
    Delegate = genlib_map:compact(#{
        entry => Position,
        ruleset_ref => RuleSetRef,
        name => RuleSet#payproc_ComputedRoutingRuleset.name,
        description => Description,
        priority => stored_priority(Priority),
        weight => stored_weight(Weight),
        routing_pin => Pin
    }),
    collect_routes(RuleSet, Chain ++ [Delegate], Revision, Callbacks).

make_route(Revision, ProviderRef, TerminalRef, Weight, Priority, Pin, Affinity) ->
    Route = hg_route:new(
        Revision,
        ProviderRef,
        TerminalRef,
        stored_weight(Weight),
        stored_priority(Priority),
        0
    ),
    maps:merge(Route, genlib_map:compact(#{affinity => Affinity, routing_pin => Pin})).

stored_weight(undefined) ->
    ?DOMAIN_CANDIDATE_WEIGHT;
stored_weight(Weight) ->
    Weight.

stored_priority(undefined) ->
    ?DOMAIN_CANDIDATE_PRIORITY;
stored_priority(Priority) ->
    Priority.

collect_terminals(#payproc_ComputedRoutingRuleset{entries = Entries}, Acc0) ->
    lists:foldr(
        fun
            (#payproc_ComputedRoutingEntry{target = {terminal, TerminalRef}, description = Description}, Acc) ->
                Acc#{TerminalRef => Description};
            (#payproc_ComputedRoutingEntry{target = {ruleset, Target}}, Acc) ->
                collect_terminals(Target#payproc_ComputedRoutingTargetRuleset.ruleset, Acc)
        end,
        Acc0,
        Entries
    ).

apply_prohibition(Table, Routes) ->
    lists:foldr(
        fun(Route, AccIn) ->
            TRef = hg_route:terminal_ref(Route),
            case maps:find(TRef, Table) of
                error ->
                    [Route | AccIn];
                {ok, Description} ->
                    [hg_route:set_prohibit({true, {'RoutingRule', Description}}, Route) | AccIn]
            end
        end,
        [],
        Routes
    ).

%%

-ifdef(TEST).

-include_lib("eunit/include/eunit.hrl").

-spec test() -> _.

-define(prv(ID), #domain_ProviderRef{id = ID}).
-define(trm(ID), #domain_TerminalRef{id = ID}).
-define(rs(ID), #domain_RoutingRulesetRef{id = ID}).

-spec collector_undefined_rules_test() -> _.
collector_undefined_rules_test() ->
    ?assertEqual(
        #{routes => [], error => {misconfiguration, {payment_routing_rules, empty}}},
        hg_route_collector:get_routes(1, #{}, undefined, callbacks([], [], fun default_resolve/2))
    ).

-spec collector_misconfiguration_policies_and_prohibitions_test() -> _.
collector_misconfiguration_policies_and_prohibitions_test() ->
    Error = {misconfiguration, {ruleset, ?rs(1), not_found}},
    Ok = {ok, ruleset([])},
    PolicyFail = callbacks_with_compute(fun(Ref, _, _) ->
        case Ref of
            ?rs(1) -> throw(Error);
            ?rs(2) -> Ok
        end
    end),
    ProhibitFail = callbacks_with_compute(fun(Ref, _, _) ->
        case Ref of
            ?rs(1) -> Ok;
            ?rs(2) -> throw(Error)
        end
    end),
    ?assertEqual(#{routes => [], error => Error}, hg_route_collector:get_routes(1, #{}, routing_rules(), PolicyFail)),
    ?assertEqual(#{routes => []}, hg_route_collector:get_routes(1, #{}, routing_rules(), ProhibitFail)),
    ?assertThrow(Error, fill_prohibition(1, #{}, routing_rules(), ProhibitFail, [])).

-spec collector_keeps_duplicate_terminal_priorities_test() -> _.
collector_keeps_duplicate_terminal_priorities_test() ->
    %% The same terminal at two priorities is two cascade slots.
    CLowPrio = entry(?trm(1), 1, 100),
    CHighPrioLowWeight = entry(?trm(1), 5, 1),
    CHighPrioHighWeight = entry(?trm(1), 5, 20),
    COther = entry(?trm(2), 1, 0),
    Callbacks = callbacks(
        [CLowPrio, COther, CHighPrioLowWeight, CHighPrioHighWeight],
        [],
        fun default_resolve/2
    ),
    #{routes := Routes} = hg_route_collector:get_routes(1, #{}, routing_rules(), Callbacks),
    ?assertEqual(
        [{?trm(1), 1, 100}, {?trm(2), 1, 0}, {?trm(1), 5, 1}, {?trm(1), 5, 20}],
        [{hg_route:terminal_ref(R), hg_route:priority(R), hg_route:weight(R)} || R <- Routes]
    ),
    UndefinedWeight = (entry(?trm(4), 1, 0))#payproc_ComputedRoutingEntry{weight = undefined},
    DefinedWeight = entry(?trm(4), 1, 2),
    UndefCallbacks = callbacks([UndefinedWeight, DefinedWeight], [], fun default_resolve/2),
    #{routes := [UndefinedRoute, DefinedRoute]} = hg_route_collector:get_routes(
        1, #{}, routing_rules(), UndefCallbacks
    ),
    ?assertEqual(?DOMAIN_CANDIDATE_WEIGHT, hg_route:weight(UndefinedRoute)),
    ?assertEqual(2, hg_route:weight(DefinedRoute)).

-spec collector_missing_terminal_error_test() -> _.
collector_missing_terminal_error_test() ->
    Entry = entry(?trm(99), 1000, 0),
    Error = {object_not_found, {1, {terminal, ?trm(99)}}},
    Callbacks = callbacks([Entry], [], fun(Ref, _) ->
        case Ref of
            ?trm(99) -> erlang:error(Error);
            _ -> {ok, ?prv(1)}
        end
    end),
    ?assertError(Error, hg_route_collector:get_routes(1, #{}, routing_rules(), Callbacks)).

-spec collector_keeps_undefined_priority_candidate_test() -> _.
collector_keeps_undefined_priority_candidate_test() ->
    Default = (entry(?trm(1), 0, 1))#payproc_ComputedRoutingEntry{priority = undefined},
    Lower = entry(?trm(1), ?DOMAIN_CANDIDATE_PRIORITY - 1, 100),
    lists:foreach(
        fun(Entries) ->
            Callbacks = callbacks(Entries, [], fun default_resolve/2),
            #{routes := Routes} = hg_route_collector:get_routes(1, #{}, routing_rules(), Callbacks),
            ?assertEqual(length(Entries), length(Routes))
        end,
        [[Default, Lower], [Lower, Default]]
    ),
    DefaultFirst = callbacks([Default, Lower], [], fun default_resolve/2),
    #{routes := [First, Second]} = hg_route_collector:get_routes(1, #{}, routing_rules(), DefaultFirst),
    ?assertEqual(?DOMAIN_CANDIDATE_PRIORITY, hg_route:priority(First)),
    ?assertEqual(1, hg_route:weight(First)),
    ?assertEqual(?DOMAIN_CANDIDATE_PRIORITY - 1, hg_route:priority(Second)),
    ?assertEqual(100, hg_route:weight(Second)).

-spec collector_nested_rulesets_test() -> _.
collector_nested_rulesets_test() ->
    Pin = #domain_RoutingPin{features = ordsets:from_list([email])},
    Inner = delegate(?rs(11), 2000, 30, undefined, [entry(?trm(3), 1, 0), entry(?trm(4), 2, 0)]),
    Outer = delegate(?rs(10), 3000, 50, Pin, [entry(?trm(2), 1000, 10), Inner]),
    Callbacks = callbacks([entry(?trm(1), 1000, 0), Outer], [], fun default_resolve/2),
    #{routes := Routes} = hg_route_collector:get_routes(1, #{}, routing_rules(), Callbacks),
    OuterDelegate = #{
        entry => 2, ruleset_ref => ?rs(10), name => <<"rs">>, priority => 3000, weight => 50, routing_pin => Pin
    },
    InnerDelegate = #{entry => 2, ruleset_ref => ?rs(11), name => <<"rs">>, priority => 2000, weight => 30},
    ?assertEqual(
        [
            {?trm(1), 1000, []},
            {?trm(2), 1000, [OuterDelegate]},
            {?trm(3), 1, [OuterDelegate, InnerDelegate]},
            {?trm(4), 2, [OuterDelegate, InnerDelegate]}
        ],
        [{hg_route:terminal_ref(R), hg_route:priority(R), hg_route:chain(R)} || R <- Routes]
    ).

-spec prohibition_reaches_nested_rulesets_test() -> _.
prohibition_reaches_nested_rulesets_test() ->
    Prohibited = [
        (entry(?trm(1), 1000, 0))#payproc_ComputedRoutingEntry{description = <<"top">>},
        delegate(?rs(10), 1000, 0, undefined, [
            (entry(?trm(3), 1000, 0))#payproc_ComputedRoutingEntry{description = <<"nested">>}
        ])
    ],
    Callbacks = callbacks([], Prohibited, fun default_resolve/2),
    Routes = [hg_route:new(1, ?prv(ID), ?trm(ID), 0, 1000, 0) || ID <- [1, 2, 3]],
    ?assertEqual(
        [{true, {'RoutingRule', <<"top">>}}, false, {true, {'RoutingRule', <<"nested">>}}],
        [
            maps:get(prohibit, hg_route:route_data(R))
         || R <- fill_prohibition(1, #{}, routing_rules(), Callbacks, Routes)
        ]
    ).

routing_rules() ->
    #domain_RoutingRules{
        policies = ?rs(1),
        prohibitions = ?rs(2)
    }.

ruleset(Entries) ->
    #payproc_ComputedRoutingRuleset{name = <<"rs">>, entries = Entries}.

entry(TerminalRef, Priority, Weight) ->
    #payproc_ComputedRoutingEntry{
        target = {terminal, TerminalRef},
        priority = Priority,
        weight = Weight
    }.

delegate(RuleSetRef, Priority, Weight, Pin, Entries) ->
    #payproc_ComputedRoutingEntry{
        target = {ruleset, #payproc_ComputedRoutingTargetRuleset{ref = RuleSetRef, ruleset = ruleset(Entries)}},
        priority = Priority,
        weight = Weight,
        pin = Pin
    }.

default_resolve(#domain_TerminalRef{id = ID}, _Revision) ->
    {ok, ?prv(ID)}.

callbacks(PolicyEntries, ProhibitEntries, Resolve) ->
    #{
        compute_ruleset => fun(Ref, _, _) ->
            case Ref of
                ?rs(1) -> {ok, ruleset(PolicyEntries)};
                ?rs(2) -> {ok, ruleset(ProhibitEntries)}
            end
        end,
        resolve_terminal => Resolve
    }.

callbacks_with_compute(Compute) ->
    #{
        compute_ruleset => Compute,
        resolve_terminal => fun default_resolve/2
    }.

-endif.
