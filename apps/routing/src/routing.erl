-module(routing).

-include_lib("damsel/include/dmsl_domain_thrift.hrl").

-export([run/2, collect/4, fill/2, filter/2, check/3, hold/3, balance/1, select/1, choose_route/1]).
-export_type([step/0, route_choice_context/0, choice_level/0, choice_option/0]).

-type step() :: {atom(), fun((routing_ctx:t()) -> routing_ctx:t())}.
-type route_choice_context() :: #{
    chosen_route => hg_route:t(),
    preferable_route => hg_route:t(),
    reject_reason => atom()
}.
%% A choice among the siblings of one ruleset: candidates and the routes chosen inside
%% nested rulesets. Path holds the delegates leading to the level from the root ruleset.
-type choice_level() :: #{
    path := [hg_route:delegate()],
    options := [choice_option()]
}.
%% Route is the candidate as it was collected, for a nested ruleset the route chosen in it.
%% Scores are the ones the option was compared with on its level.
-type choice_option() :: #{
    route := hg_route:t(),
    delegate => hg_route:delegate(),
    scores := hg_route:score(),
    chosen := boolean()
}.
-type initial_rejection_group() :: atom().
-type check_result() :: ok | {error, term()}.
-type hold_result() :: check_result() | {held, term()}.

-define(ZERO, 0).

%% Domain errors stop the plan; exceptions propagate to the caller's retry mechanism.
-spec run(routing_ctx:t(), [step()]) -> routing_ctx:t().
run(State, []) ->
    State;
run(#{error := Error} = State, _) when Error =/= undefined ->
    State;
run(State, [{_Name, Step} | Rest]) ->
    run(Step(State), Rest).

-spec collect(hg_route:revision(), map(), hg_route_collector:routing_rules(), hg_route_collector:callbacks()) ->
    routing_ctx:t().
collect(Revision, Varset, Rules, Callbacks) ->
    routing_ctx:from_result(hg_route_collector:get_routes(Revision, Varset, Rules, Callbacks)).

-spec fill(routing_ctx:t(), fun(([hg_route:t()]) -> [hg_route:t()])) -> routing_ctx:t().
fill(State, Fill) ->
    State#{candidates := Fill(routing_ctx:candidates(State))}.

-spec filter(routing_ctx:t(), [{atom(), term()}]) -> routing_ctx:t().
filter(State, Keys) ->
    #{routes := Accepted, rejections := Rejections} = filter_routes(routing_ctx:candidates(State), Keys),
    %% First key wins on a single route. Groups are applied in reverse, so that same key
    %% becomes latest_rejection when several routes were rejected for different reasons.
    lists:foldl(
        fun({Group, _}, Acc) ->
            routing_ctx:append_rejected_routes(Group, Accepted, maps:get(Group, Rejections, []), Acc)
        end,
        State,
        lists:reverse(Keys)
    ).

-spec check(routing_ctx:t(), atom(), fun((hg_route:t()) -> check_result())) -> routing_ctx:t().
check(State, Group, Check) ->
    lists:foldl(
        fun(Route, Acc) ->
            case Check(Route) of
                ok -> Acc;
                {error, Reason} -> routing_ctx:reject(Group, hg_route:set_rejection_reason(Reason, Route), Acc)
            end
        end,
        State,
        routing_ctx:candidates(State)
    ).

%% A rejected candidate may still have a hold and must remain available for compensation.
-spec hold(routing_ctx:t(), atom(), fun((hg_route:t()) -> hold_result())) -> routing_ctx:t().
hold(State, Group, Hold) ->
    lists:foldl(
        fun(Route, Acc) ->
            case Hold(Route) of
                ok ->
                    routing_ctx:account(Route, Acc);
                {held, Reason} ->
                    routing_ctx:reject(
                        Group, hg_route:set_rejection_reason(Reason, Route), routing_ctx:account(Route, Acc)
                    );
                {error, Reason} ->
                    routing_ctx:reject(Group, hg_route:set_rejection_reason(Reason, Route), Acc)
            end
        end,
        State,
        routing_ctx:candidates(State)
    ).

-spec balance(routing_ctx:t()) -> routing_ctx:t().
balance(State) ->
    case is_nested(routing_ctx:candidates(State)) of
        %% Nested rulesets are balanced level by level while choosing, see choose_route/1
        true -> State;
        false -> fill(State, fun hg_route_balancer:fill/1)
    end.

-spec select(routing_ctx:t()) -> routing_ctx:t().
select(State) ->
    case routing_ctx:candidates(State) of
        [] ->
            State;
        Routes ->
            {Chosen, Meta, Levels} = choose(Routes),
            routing_ctx:set_choice_levels(Levels, routing_ctx:set_choosen(Chosen, Meta, State))
    end.

-spec filter_routes([hg_route:t()], [{atom(), term()}]) ->
    #{
        routes := [hg_route:t()],
        rejections => #{initial_rejection_group() => [hg_route:t()]}
    }.
filter_routes(Routes, Keys) ->
    {Accepted, Rejections} = lists:foldr(
        fun(Route, {AcceptedAcc, RejectionsAcc}) ->
            case route_rejection_reason(Route, Keys) of
                undefined ->
                    {[Route | AcceptedAcc], RejectionsAcc};
                {Group, _} = Reason ->
                    RejectedRoute = hg_route:set_rejection_reason(Reason, Route),
                    GroupRoutes = maps:get(Group, RejectionsAcc, []),
                    {AcceptedAcc, RejectionsAcc#{Group => [RejectedRoute | GroupRoutes]}}
            end
        end,
        {[], #{}},
        Routes
    ),
    #{routes => Accepted, rejections => Rejections}.

route_rejection_reason(Route, Keys) ->
    Data = hg_route:route_data(Route),
    get_rejection_reason(Keys, Data).

get_rejection_reason([{Key, Value} | Rest], Data) ->
    case maps:get(Key, Data, undefined) of
        {Value, Reason} ->
            {Key, {Value, Reason}};
        Value ->
            {Key, Value};
        _ ->
            get_rejection_reason(Rest, Data)
    end;
get_rejection_reason([], _) ->
    undefined.

-spec choose_route([hg_route:t()]) -> {hg_route:t(), route_choice_context()}.
choose_route(Routes) ->
    {Chosen, Meta, _Levels} = choose(Routes),
    {Chosen, Meta}.

-spec choose([hg_route:t()]) -> {hg_route:t(), route_choice_context(), [choice_level()]}.
choose(Routes) ->
    {ChosenScoredRoute, IdealRoute, Levels} =
        case is_nested(Routes) of
            true ->
                find_best_nested_routes(Routes);
            false ->
                {Chosen, Ideal} = find_best_routes(Routes),
                {Chosen, Ideal, []}
        end,
    RouteChoiceContext = get_route_choice_context(ChosenScoredRoute, IdealRoute),
    {ChosenScoredRoute, RouteChoiceContext, Levels}.

%%

is_nested(Routes) ->
    lists:any(fun(Route) -> hg_route:chain(Route) =/= [] end, Routes).

%% Rulesets are folded bottom up. On each level the siblings of one ruleset are compared:
%% candidates and delegates. A delegate is represented by the route chosen inside its
%% ruleset, with the delegate's own priority, weight and pin, and with the scores of the
%% chosen route otherwise (fault detector, affinity, blacklist). Routes are balanced among
%% siblings only. Returns the chosen and the ideal routes as they were given, and the levels
%% of the choice: what each level compared, with the scores as they were compared. The root
%% level comes first, and each level is followed by the levels below it.
-spec find_best_nested_routes([hg_route:t()]) ->
    {Chosen :: hg_route:t(), Ideal :: hg_route:t(), [choice_level()]}.
find_best_nested_routes(Routes) ->
    {{_, Chosen}, {_, Ideal}, Levels} = choose_level([{Route, hg_route:chain(Route), Route} || Route <- Routes], []),
    {Chosen, Ideal, Levels}.

choose_level(Items, Path) ->
    Options = level_options(Items, Path),
    Balanced = hg_route_balancer:fill([Route || #{chosen := {Route, _}} <- Options]),
    Indexed = lists:zip3(lists:seq(1, length(Options)), Balanced, Options),
    Chosen = [{Route, {Index, Origin}} || {Index, Route, #{chosen := {_, Origin}}} <- Indexed],
    Ideal = [
        {hg_route:set_weight(hg_route:weight(Balanced1), Route), Origin}
     || {Balanced1, #{ideal := {Route, Origin}}} <- lists:zip(Balanced, Options)
    ],
    {ChosenRoute, {ChosenIndex, ChosenOrigin}} = fold_best_option(fun better_route/2, Chosen),
    Level = #{
        path => Path,
        options => [
            genlib_map:compact(#{
                route => Origin,
                delegate => maps:get(delegate, Option, undefined),
                scores => hg_route:score(Balanced1),
                chosen => Index =:= ChosenIndex
            })
         || {Index, Balanced1, #{chosen := {_, Origin}} = Option} <- Indexed
        ]
    },
    Nested = lists:append([maps:get(levels, Option, []) || Option <- Options]),
    {{ChosenRoute, ChosenOrigin}, fold_best_option(fun better_route_ideal/2, Ideal), [Level | Nested]}.

%% Siblings keep the order of their first routes, so earlier siblings win ties. Routes under
%% one delegate entry form one sibling, even when another entry refers to the same ruleset.
level_options(Items, Path) ->
    {Order, Groups} = lists:foldl(
        fun
            ({Route, [], Origin}, {OrderAcc, GroupsAcc}) ->
                {[{candidate, Route, Origin} | OrderAcc], GroupsAcc};
            ({Route, [#{entry := Entry} = Delegate | Chain], Origin}, {OrderAcc, GroupsAcc}) ->
                Item = {Route, Chain, Origin},
                case maps:find(Entry, GroupsAcc) of
                    error ->
                        {[{delegate, Entry, Delegate} | OrderAcc], GroupsAcc#{Entry => [Item]}};
                    {ok, Group} ->
                        {OrderAcc, GroupsAcc#{Entry => [Item | Group]}}
                end
        end,
        {[], #{}},
        Items
    ),
    [level_option(Option, Groups, Path) || Option <- lists:reverse(Order)].

level_option({candidate, Route, Origin}, _Groups, _Path) ->
    #{chosen => {Route, Origin}, ideal => {Route, Origin}};
level_option({delegate, Entry, Delegate}, Groups, Path) ->
    {{Chosen, ChosenOrigin}, {Ideal, IdealOrigin}, Levels} =
        choose_level(lists:reverse(maps:get(Entry, Groups)), Path ++ [Delegate]),
    #{
        chosen => {hg_route:as_delegate(Delegate, Chosen), ChosenOrigin},
        ideal => {hg_route:as_delegate(Delegate, Ideal), IdealOrigin},
        delegate => Delegate,
        levels => Levels
    }.

fold_best_option(Better, [First | Rest]) ->
    lists:foldl(
        fun({Route, Origin}, {BestRoute, BestOrigin}) ->
            case Better(BestRoute, Route) of
                {left, Winner} -> {Winner, BestOrigin};
                {right, Winner} -> {Winner, Origin}
            end
        end,
        First,
        Rest
    ).

-spec find_best_routes([hg_route:t()]) -> {Chosen :: hg_route:t(), Ideal :: hg_route:t()}.
find_best_routes([Route]) ->
    {Route, Route};
find_best_routes([First | Rest]) ->
    %% In old master, equal scores were broken by route term order.
    %% After route maps transition this is non-stable, so keep the earlier
    %% candidate explicitly when scores are equal.
    lists:foldl(
        fun(RouteIn, {CurrentRouteChosen, CurrentRouteIdeal}) ->
            NewRouteIdeal = select_better_route_ideal(CurrentRouteIdeal, RouteIn),
            NewRouteChosen = select_better_route(CurrentRouteChosen, RouteIn),
            {NewRouteChosen, NewRouteIdeal}
        end,
        {First, First},
        Rest
    ).

select_better_route_ideal(Left, Right) ->
    {_, Winner} = better_route_ideal(Left, Right),
    Winner.

better_route_ideal(Left, Right) ->
    case better_route(set_ideal_score(Left), set_ideal_score(Right)) of
        {left, _} -> {left, Left};
        {right, _} -> {right, Right}
    end.

set_ideal_score(Route0) ->
    Route1 = hg_route:set_availability(1, 1.0, Route0),
    hg_route:set_conversion(1, 1.0, Route1).

select_better_route(Left, Right) ->
    {_, Winner} = better_route(Left, Right),
    Winner.

better_route(Left, Right) ->
    LeftPin = hg_route:pin_hash(Left),
    RightPin = hg_route:pin_hash(Right),
    case {LeftPin, RightPin} of
        _ when LeftPin /= ?ZERO, RightPin /= ?ZERO, RightPin == LeftPin ->
            select_better_pinned_route(Left, Right);
        _ ->
            select_better_regular_route(Left, Right)
    end.

select_better_pinned_route(Left, Right) ->
    %% Compare pinned siblings without the random bucket, then keep the bucket on the winner
    %% so the whole pin-group preserves its share in later pairwise comparisons.
    GroupRandomCondition = max(hg_route:weight(Left), hg_route:weight(Right)),
    LeftScore = (hg_route:score(Left))#domain_PaymentRouteScores{
        random_condition = 0,
        route_pin = erlang:phash2(hg_route:pin_identity(Left))
    },
    RightScore = (hg_route:score(Right))#domain_PaymentRouteScores{
        random_condition = 0,
        route_pin = erlang:phash2(hg_route:pin_identity(Right))
    },

    case max(LeftScore, RightScore) of
        LeftScore ->
            {left, hg_route:set_weight(GroupRandomCondition, Left)};
        RightScore ->
            {right, hg_route:set_weight(GroupRandomCondition, Right)}
    end.

select_better_regular_route(Left, Right) ->
    LeftScore = (hg_route:score(Left))#domain_PaymentRouteScores{
        route_pin = 0
    },
    RightScore = (hg_route:score(Right))#domain_PaymentRouteScores{
        route_pin = 0
    },
    case max(LeftScore, RightScore) of
        LeftScore ->
            {left, Left};
        RightScore ->
            {right, Right}
    end.

get_route_choice_context(SameRoute, SameRoute) ->
    #{
        chosen_route => SameRoute
    };
get_route_choice_context(ChosenRoute, IdealRoute) ->
    #{
        chosen_route => ChosenRoute,
        preferable_route => IdealRoute,
        reject_reason => map_route_switch_reason(hg_route:score(ChosenRoute), hg_route:score(IdealRoute))
    }.

map_route_switch_reason(SameScores, SameScores) ->
    unknown;
map_route_switch_reason(RealScores, IdealScores) when
    is_record(RealScores, 'domain_PaymentRouteScores'); is_record(IdealScores, 'domain_PaymentRouteScores')
->
    Zipped = lists:zip(tuple_to_list(RealScores), tuple_to_list(IdealScores)),
    DifferenceIdx = find_idx_of_difference(Zipped),
    lists:nth(DifferenceIdx, record_info(fields, 'domain_PaymentRouteScores')).

find_idx_of_difference(ZippedList) ->
    find_idx_of_difference(ZippedList, 0).

find_idx_of_difference([{Same, Same} | Rest], I) ->
    find_idx_of_difference(Rest, I + 1);
find_idx_of_difference(_, I) ->
    I.

%%

-ifdef(TEST).

-include_lib("eunit/include/eunit.hrl").
-include_lib("damsel/include/dmsl_domain_thrift.hrl").

-spec test() -> _.

-type testcase() :: {_, fun(() -> _)}.

-define(prv(ID), #domain_ProviderRef{id = ID}).
-define(trm(ID), #domain_TerminalRef{id = ID}).

-spec pipeline_compensation_and_extension_test() -> _.
pipeline_compensation_and_extension_test() ->
    A = new_route(1, 1, 0, {1, 1.0}, {1, 1.0}),
    B = new_route(1, 2, 0, {1, 1.0}, {1, 1.0}),
    C = new_route(1, 3, 0, {1, 1.0}, {1, 1.0}),
    State = routing_ctx:new([A, B, C]),
    ?assertEqual([], routing_ctx:accounted_candidates(State)),
    Result = run(State, [
        {hold, fun(S) ->
            hold(S, limits, fun
                (R) when R =:= A -> ok;
                (R) when R =:= B -> {held, overflow};
                (_) -> {error, invalid_limit}
            end)
        end},
        {external_selection, fun(S) ->
            ?assertEqual([A], routing_ctx:candidates(S)),
            ?assertEqual([A, B], routing_ctx:accounted_candidates(S)),
            routing_ctx:set_error({quote, missing}, S)
        end},
        {after_failure, fun(S) -> routing_ctx:set_error({unexpected_step, ran}, S) end}
    ]),
    ?assertEqual({quote, missing}, routing_ctx:error(Result)),
    ?assertEqual([A, B], routing_ctx:accounted_candidates(Result)),
    ?assertEqual([overflow, invalid_limit], [hg_route:rejection_reason(R) || R <- routing_ctx:rejected_routes(Result)]).

-spec pipeline_infrastructure_error_test() -> _.
pipeline_infrastructure_error_test() ->
    Error = {woody_error, {system, result_unknown, <<"timeout">>}},
    ?assertError(
        Error,
        run(routing_ctx:new([]), [
            {hold, fun(S) ->
                case routing_ctx:candidates(S) of
                    [] -> error(Error);
                    _ -> S
                end
            end}
        ])
    ).

-spec record_comparsion_test() -> _.
record_comparsion_test() ->
    Bigger = new_route(42, 42, 0, {1, 0.5}, {1, 0.5}),
    Middle = new_route(50, 50, 0, {1, 0.1}, {1, 0.5}),
    Smaller = new_route(99, 99, 0, {0, 0.1}, {1, 0.5}),
    ?assertEqual(Bigger, select_better_route(Bigger, Smaller)),
    ?assertEqual(Middle, select_better_route(Middle, Smaller)),
    ?assertEqual(Bigger, select_better_route(Bigger, Middle)),
    ?assertMatch(
        {?trm(42), _},
        balance_and_choose_route([
            Bigger,
            Smaller
        ])
    ),
    ?assertMatch(
        {?trm(50), _},
        balance_and_choose_route([
            Middle,
            Smaller
        ])
    ),
    ?assertMatch(
        {?trm(42), _},
        balance_and_choose_route([
            Middle,
            Bigger
        ])
    ).

-spec tie_case_prefers_earlier_route_test() -> _.
tie_case_prefers_earlier_route_test() ->
    RouteFirst = new_route(1, 1, 0, {1, 1.0}, {1, 1.0}),
    RouteSecond = new_route(2, 2, 0, {1, 1.0}, {1, 1.0}),
    ?assertMatch(
        {?trm(1), _},
        balance_and_choose_route([RouteFirst, RouteSecond])
    ),
    ?assertMatch(
        {?trm(2), _},
        balance_and_choose_route([RouteSecond, RouteFirst])
    ).

-spec pin_random_test() -> _.
pin_random_test() ->
    Pin = #{email => <<"example@mail.com">>},
    Route1 = new_route(1, 1, 50, {1, 0.0}, {1, 0.0}, Pin),
    Route2 = new_route(2, 2, 50, {1, 0.0}, {1, 0.0}, Pin),
    lists:foldl(
        fun(_I, Acc) ->
            {ST, _} = Route = balance_and_choose_route([Route1, Route2]),
            case Acc of
                undefined ->
                    Route;
                {ST, _} ->
                    Route;
                _ ->
                    error({Route, Acc})
            end
        end,
        undefined,
        lists:seq(0, 1000)
    ).

-spec diff_pin_test() -> _.
diff_pin_test() ->
    Pin = #{email => <<"example@mail.com">>},
    Route1 = new_route(1, 1, 50, {1, 0.0}, {1, 0.0}, Pin),
    Route2 = new_route(1, 2, 50, {1, 0.0}, {1, 0.0}, Pin),
    Route3 = new_route(1, 3, 50, {1, 0.0}, {1, 0.0}, Pin#{client_ip => <<"IP">>}),
    {I1, I2, I3} = lists:foldl(
        fun(_I, {Iter1, Iter2, Iter3}) ->
            {ST, _} = balance_and_choose_route([Route1, Route2, Route3]),
            case ST of
                ?trm(1) ->
                    {Iter1 + 1, Iter2, Iter3};
                ?trm(2) ->
                    {Iter1, Iter2 + 1, Iter3};
                ?trm(3) ->
                    {Iter1, Iter2, Iter3 + 1}
            end
        end,
        {0, 0, 0},
        lists:seq(0, 1000)
    ),
    case {I1, I2} of
        {0, S} when S > 400 ->
            true;
        {S, 0} when S > 400 ->
            true;
        SomethingElse ->
            error({{i1, i2}, SomethingElse})
    end,
    case I3 of
        _ when I3 > 300 ->
            true;
        _ ->
            error({i3, I3})
    end.

-spec pin_weight_test() -> _.
pin_weight_test() ->
    Pin0 = #{email => <<"example@mail.com">>},
    Pin1 = #{email => <<"example1@mail.com">>},
    Route1 = new_route(1, 1, 50, {1, 0.0}, {1, 0.0}, Pin0),
    Route2 = new_route(1, 2, 50, {1, 0.0}, {1, 0.0}, Pin0),
    Route3 = new_route(1, 1, 50, {1, 0.0}, {1, 0.0}, Pin1),
    Route4 = new_route(1, 2, 50, {1, 0.0}, {1, 0.0}, Pin1),
    true = lists:foldl(
        fun(_I, _A) ->
            {BalancedRoute1, _} = balance_and_choose_route([Route1, Route2]),
            {BalancedRoute2, _} = balance_and_choose_route([Route3, Route4]),
            case true of
                _ when BalancedRoute1 == ?trm(1), BalancedRoute2 == ?trm(2) ->
                    true;
                _ ->
                    error({BalancedRoute1, BalancedRoute2})
            end
        end,
        true,
        lists:seq(0, 1000)
    ).

new_route(PNum, TNum, Weight, {ACond, AValue}, {CCond, CValue}) ->
    new_route(PNum, TNum, Weight, {ACond, AValue}, {CCond, CValue}, #{}).

new_route(PNum, TNum, Weight, {ACond, AValue}, {CCond, CValue}, Pin) ->
    Route0 = hg_route:new(
        1, ?prv(PNum), ?trm(TNum), Weight, ?DOMAIN_CANDIDATE_PRIORITY, hg_payment_route_pin:hash(Pin)
    ),
    Route1 = hg_route:set_availability(ACond, AValue, Route0),
    hg_route:set_conversion(CCond, CValue, Route1).

balance_and_choose_route(Routes0) ->
    Routes1 = hg_route_balancer:fill(Routes0),
    {Route, Ctx} = choose_route(Routes1),
    {hg_route:terminal_ref(Route), {Route, Ctx}}.

-spec filter_routes_splits_accepted_and_rejected_test() -> _.
filter_routes_splits_accepted_and_rejected_test() ->
    AcceptedRoute = new_route(1, 1, 0, {1, 1.0}, {1, 1.0}),
    RejectedByTerms = hg_route:set_accepted(
        {false, {rejected, {'ProvisionTermSet', undefined}}},
        new_route(1, 2, 0, {1, 1.0}, {1, 1.0})
    ),
    RejectedByProhibition = hg_route:set_prohibit(
        {true, <<"blocked">>},
        new_route(1, 3, 0, {1, 1.0}, {1, 1.0})
    ),
    RejectedByBlacklist = hg_route:set_blacklisted(
        1,
        new_route(1, 4, 0, {1, 1.0}, {1, 1.0})
    ),
    Result = #{
        routes => [AcceptedRoute],
        rejections => #{
            accepted => [
                hg_route:set_rejection_reason(
                    {accepted, {false, {rejected, {'ProvisionTermSet', undefined}}}}, RejectedByTerms
                )
            ],
            prohibit => [
                hg_route:set_rejection_reason({prohibit, {true, <<"blocked">>}}, RejectedByProhibition)
            ],
            blacklisted => [
                hg_route:set_rejection_reason({blacklisted, 1}, RejectedByBlacklist)
            ]
        }
    },
    ?assertMatch(
        Result,
        filter_routes(
            [AcceptedRoute, RejectedByTerms, RejectedByProhibition, RejectedByBlacklist],
            [{accepted, false}, {prohibit, true}, {blacklisted, 1}]
        )
    ).

-spec filter_keeps_prohibition_when_terms_also_fail_test() -> _.
filter_keeps_prohibition_when_terms_also_fail_test() ->
    Banned = hg_route:set_prohibit(
        {true, <<"blocked">>},
        hg_route:set_accepted(
            {false, {rejected, {'ProvisionTermSet', undefined}}},
            new_route(1, 1, 0, {1, 1.0}, {1, 1.0})
        )
    ),
    TermsOnly = hg_route:set_accepted(
        {false, {rejected, {'ProvisionTermSet', undefined}}},
        new_route(1, 2, 0, {1, 1.0}, {1, 1.0})
    ),
    Result = filter(routing_ctx:new([Banned, TermsOnly]), [
        {prohibit, true}, {blacklisted, 1}, {accepted, false}
    ]),
    ?assertEqual([], routing_ctx:candidates(Result)),
    ?assertEqual(prohibit, maps:get(latest_rejection, Result)),
    ?assertMatch(
        #{
            prohibit := [#{terminal_ref := ?trm(1), rejection_reason := {prohibit, {true, <<"blocked">>}}}],
            accepted := [#{terminal_ref := ?trm(2), rejection_reason := {accepted, {false, {rejected, _}}}}]
        },
        maps:get(rejections, Result)
    ).

-spec preferable_route_scoring_test_() -> [testcase()].
preferable_route_scoring_test_() ->
    RouteFallback0 = hg_route:new(1, ?prv(2), ?trm(99), 0, 0, 0),
    RouteFallback1 = hg_route:set_availability(1, 1.0, RouteFallback0),
    RouteFallback2 = hg_route:set_conversion(1, 1.0, RouteFallback1),
    [
        ?_assertMatch(
            {?trm(1), _},
            balance_and_choose_route([
                new_route(1, 1, 0, {1, 1.0}, {1, 1.0}),
                RouteFallback2
            ])
        ),
        ?_assertMatch(
            {?trm(3), _},
            balance_and_choose_route([
                new_route(1, 1, 0, {0, 0.6}, {0, 0.4}),
                new_route(1, 2, 0, {0, 0.6}, {0, 0.4}),
                new_route(1, 3, 0, {1, 1.0}, {1, 1.0})
            ])
        ),
        ?_assertMatch(
            {
                ?trm(99),
                {_, #{
                    preferable_route := #{terminal_ref := ?trm(1)},
                    reject_reason := availability_condition
                }}
            },
            balance_and_choose_route([
                new_route(1, 1, 0, {0, 0.6}, {0, 0.4}),
                RouteFallback2
            ])
        ),
        ?_assertMatch(
            {
                ?trm(99),
                {_, #{
                    preferable_route := #{terminal_ref := ?trm(1)},
                    reject_reason := conversion_condition
                }}
            },
            balance_and_choose_route([
                new_route(1, 1, 0, {1, 0.9}, {0, 0.2}),
                RouteFallback2
            ])
        ),
        ?_assertMatch(
            {
                ?trm(1),
                {_, #{
                    preferable_route := #{terminal_ref := ?trm(2)},
                    reject_reason := conversion
                }}
            },
            balance_and_choose_route([
                new_route(1, 2, 0, {1, 1.0}, {1, 0.9}),
                new_route(1, 1, 0, {1, 1.0}, {1, 1.0})
            ])
        ),
        ?_assertMatch(
            {
                ?trm(1),
                {_, #{
                    preferable_route := #{terminal_ref := ?trm(2)},
                    reject_reason := availability
                }}
            },
            balance_and_choose_route([
                new_route(1, 2, 0, {1, 0.9}, {1, 0.9}),
                new_route(1, 1, 0, {1, 1.0}, {1, 1.0}),
                RouteFallback2
            ])
        )
    ].

-spec prefer_priority_over_availability_test() -> _.
prefer_priority_over_availability_test() ->
    Route1 = new_route(1, 1, 0, {1, 0.7}, {1, 0.7}),
    Route2 = hg_route:set_priority(1005, new_route(2, 2, 0, {1, 0.5}, {1, 0.7})),
    Route3 = new_route(3, 3, 0, {1, 0.7}, {1, 0.7}),
    Routes = [Route1, Route2, Route3],

    ?assertMatch({?trm(2), _}, balance_and_choose_route(Routes)).

-spec prefer_priority_over_conversion_test() -> _.
prefer_priority_over_conversion_test() ->
    Route1 = new_route(1, 1, 0, {1, 0.7}, {1, 0.7}),
    Route2 = hg_route:set_priority(1005, new_route(2, 2, 0, {1, 0.7}, {1, 0.5})),
    Route3 = new_route(3, 3, 0, {1, 0.7}, {1, 0.7}),
    Routes = [Route1, Route2, Route3],

    ?assertMatch({?trm(2), _}, balance_and_choose_route(Routes)).

-define(rs(ID), #domain_RoutingRulesetRef{id = ID}).

delegate(ID, Priority, Weight) ->
    delegate(ID, ID, Priority, Weight).

delegate(Entry, ID, Priority, Weight) ->
    #{entry => Entry, ruleset_ref => ?rs(ID), priority => Priority, weight => Weight}.

nested_route(TNum, Priority, Weight, Chain) ->
    hg_route:set_chain(Chain, hg_route:set_priority(Priority, new_route(TNum, TNum, Weight, {1, 1.0}, {1, 1.0}))).

choose_terminal(Routes) ->
    {Route, _} = choose_route(Routes),
    (hg_route:terminal_ref(Route))#domain_TerminalRef.id.

%% C1 p3000 · Pool p2000 [C3, C4 with affinity] · C2 p1000: the pool keeps its place in the
%% cascade, and affinity is compared inside the pool only
-spec nested_cascade_test() -> _.
nested_cascade_test() ->
    Pool = delegate(10, 2000, 0),
    C1 = nested_route(1, 3000, 0, []),
    C2 = nested_route(2, 1000, 0, []),
    C3 = nested_route(3, 1000, 50, [Pool]),
    C4 = hg_route:set_affinity_rank(1, nested_route(4, 1000, 50, [Pool])),
    ?assertEqual(1, choose_terminal([C1, C2, C3, C4])),
    ?assertEqual(4, choose_terminal([C2, C3, C4])),
    ?assertEqual(3, choose_terminal([C2, C3])),
    ?assertEqual(2, choose_terminal([C2])).

%% Priorities inside a ruleset are compared only with each other
-spec nested_priorities_are_local_test() -> _.
nested_priorities_are_local_test() ->
    Provider = delegate(10, 1000, 0),
    Sibling = nested_route(1, 2000, 0, []),
    Main = nested_route(2, 5000, 0, [Provider]),
    Reserve = nested_route(3, 1, 0, [Provider]),
    ?assertEqual(1, choose_terminal([Main, Reserve, Sibling])),
    ?assertEqual(2, choose_terminal([Main, Reserve])),
    ?assertEqual(3, choose_terminal([Reserve])).

%% Provider A (A1, A2) and B1 share traffic 50/50, and so do A1 and A2. After A1 fails,
%% the share of A doesn't change
-spec nested_two_level_weight_test() -> _.
nested_two_level_weight_test() ->
    _ = rand:seed(exsss, {1, 2, 3}),
    A = delegate(10, 1000, 50),
    A1 = nested_route(1, 1000, 50, [A]),
    A2 = nested_route(2, 1000, 50, [A]),
    B1 = nested_route(3, 1000, 50, []),
    First = [choose_terminal([A1, A2, B1]) || _ <- lists:seq(1, 2000)],
    ?assert(abs(count(1, First) - 500) < 80),
    ?assert(abs(count(2, First) - 500) < 80),
    ?assert(abs(count(3, First) - 1000) < 100),
    Second = [choose_terminal([A2, B1]) || _ <- lists:seq(1, 2000)],
    ?assert(abs(count(2, Second) - 1000) < 100).

%% Two entries may refer to the same ruleset with different settings. Each is a sibling of
%% its own: Low p1000 · C1 p1500 · High p2000, where Low and High both refer to ruleset 10
-spec nested_same_ruleset_delegates_test() -> _.
nested_same_ruleset_delegates_test() ->
    Low = delegate(1, 10, 1000, 0),
    High = delegate(3, 10, 2000, 0),
    C1 = nested_route(1, 1500, 0, []),
    ?assertEqual(2, choose_terminal([nested_route(2, 1000, 0, [Low]), C1, nested_route(2, 1000, 0, [High])])),
    ?assertEqual(1, choose_terminal([nested_route(2, 1000, 0, [Low]), C1])).

%% The delegate is chosen by its own fault detector state: the state of the route chosen
%% inside its ruleset
-spec nested_delegate_uses_chosen_route_scores_test() -> _.
nested_delegate_uses_chosen_route_scores_test() ->
    Pool = delegate(10, 2000, 0),
    Dead = hg_route:set_availability(0, 0.1, nested_route(1, 1000, 0, [Pool])),
    Sibling = nested_route(2, 1000, 0, []),
    {Chosen, Meta} = choose_route([Dead, Sibling]),
    ?assertEqual(?trm(2), hg_route:terminal_ref(Chosen)),
    ?assertMatch(#{preferable_route := #{terminal_ref := ?trm(1)}, reject_reason := availability_condition}, Meta).

%% Among pinned siblings a delegate is identified by its ruleset, so the choice among siblings
%% doesn't depend on what is chosen inside
-spec nested_delegate_pin_test() -> _.
nested_delegate_pin_test() ->
    PinHash = hg_payment_route_pin:hash(#{email => <<"example@mail.com">>}),
    Pinned = fun(Delegate) -> Delegate#{pin_hash => PinHash} end,
    A = Pinned(delegate(10, 1000, 50)),
    B = Pinned(delegate(11, 1000, 50)),
    Routes = [
        nested_route(1, 1000, 50, [A]),
        nested_route(2, 1000, 50, [A]),
        nested_route(3, 1000, 50, [B]),
        nested_route(4, 1000, 50, [B])
    ],
    Providers = lists:usort([
        case choose_terminal(Routes) of
            T when T < 3 -> a;
            _ -> b
        end
     || _ <- lists:seq(1, 200)
    ]),
    ?assertEqual(1, length(Providers)),
    %% Whatever is left inside, the provider stays the same
    Expected = hd(Providers),
    ?assertEqual(
        [Expected],
        lists:usort([
            case choose_terminal([R || R <- Routes, hg_route:terminal_ref(R) =/= ?trm(Excluded)]) of
                T when T < 3 -> a;
                _ -> b
            end
         || Excluded <- [1, 2, 3, 4]
        ])
    ).

%% C1 p3000 · Pool p4000 [C2 p1000, C3 p500]: each level records its options with the scores
%% they were compared with, so the pool competes with its own priority, not with its route's
-spec nested_choice_levels_test() -> _.
nested_choice_levels_test() ->
    Pool = delegate(2, 50, 4000, 0),
    C1 = nested_route(1, 3000, 0, []),
    C2 = nested_route(2, 1000, 0, [Pool]),
    C3 = nested_route(3, 500, 0, [Pool]),
    {Chosen, _Meta, Levels} = choose([C1, C2, C3]),
    ?assertEqual(?trm(2), hg_route:terminal_ref(Chosen)),
    Option = fun(#{route := R, scores := Scores, chosen := IsChosen} = O) ->
        {
            (hg_route:terminal_ref(R))#domain_TerminalRef.id,
            maps:is_key(delegate, O),
            Scores#domain_PaymentRouteScores.terminal_priority_rating,
            IsChosen
        }
    end,
    ?assertMatch(
        [
            #{path := [], options := [_, #{delegate := Pool}]},
            #{path := [Pool], options := [_, _]}
        ],
        Levels
    ),
    ?assertEqual(
        [
            [{1, false, 3000, false}, {2, true, 4000, true}],
            [{2, false, 1000, true}, {3, false, 500, false}]
        ],
        [lists:map(Option, Options) || #{options := Options} <- Levels]
    ),
    ?assertMatch({_, _, []}, choose([C1, nested_route(4, 1000, 0, [])])).

%% A weighted level records the result of the draw: 1 for the option drawn, 0 for the rest
-spec nested_choice_levels_weight_test() -> _.
nested_choice_levels_weight_test() ->
    A = delegate(10, 1000, 50),
    {_, _, [#{options := Options} | _]} = choose([nested_route(1, 1000, 50, [A]), nested_route(2, 1000, 50, [])]),
    Draws = [Scores#domain_PaymentRouteScores.random_condition || #{scores := Scores} <- Options],
    ?assertEqual([0, 1], lists:sort(Draws)),
    ?assertEqual([true], [
        IsChosen
     || #{scores := #domain_PaymentRouteScores{random_condition = 1}, chosen := IsChosen} <- Options
    ]).

-spec nested_balance_is_deferred_test() -> _.
nested_balance_is_deferred_test() ->
    Routes = [nested_route(1, 1000, 50, [delegate(10, 1000, 0)]), nested_route(2, 1000, 50, [])],
    State = balance(routing_ctx:new(Routes)),
    ?assertEqual(Routes, routing_ctx:candidates(State)).

count(X, List) ->
    length([Y || Y <- List, Y =:= X]).

-spec affinity_after_priority_test() -> _.
affinity_after_priority_test() ->
    Bound = hg_route:set_affinity_rank(1, new_route(1, 1, 50, {1, 1.0}, {1, 1.0})),
    Higher = hg_route:set_priority(?DOMAIN_CANDIDATE_PRIORITY + 1, new_route(2, 2, 50, {1, 1.0}, {1, 1.0})),
    Same = new_route(3, 3, 50, {1, 1.0}, {1, 1.0}),
    ?assertMatch({?trm(2), _}, balance_and_choose_route([Bound, Higher, Same])),
    ?assertEqual(
        [?trm(1)], lists:usort([element(1, balance_and_choose_route([Same, Bound])) || _ <- lists:seq(1, 100)])
    ).

-spec balance_surviving_routes_test() -> _.
balance_surviving_routes_test() ->
    A = hg_route:set_prohibit(true, hg_route:new(1, ?prv(1), ?trm(1), 50, 0, 0)),
    B = hg_route:new(1, ?prv(2), ?trm(2), 25, 0, 0),
    C = hg_route:new(1, ?prv(3), ?trm(3), 25, 0, 0),
    _ = rand:seed(exsss, {31, 41, 59}),
    Chosen = lists:map(
        fun(_) ->
            #{routes := Survivors} = filter_routes([A, B, C], [{prohibit, true}]),
            {Route, _} = choose_route(hg_route_balancer:fill(Survivors)),
            hg_route:terminal_ref(Route)
        end,
        lists:seq(1, 1000)
    ),
    ?assertNot(lists:member(?trm(1), Chosen)),
    ?assert(abs(length([T || T <- Chosen, T =:= ?trm(2)]) - 500) < 80).

-endif.
