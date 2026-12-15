-module(hg_routing_explanation).

-include_lib("damsel/include/dmsl_domain_thrift.hrl").
-include_lib("damsel/include/dmsl_payproc_thrift.hrl").
-include_lib("hellgate/include/hg_invoice_payment.hrl").

%% API
-export([get_explanation/2]).

-type st() :: #st{}.
-type explanation() :: dmsl_payproc_thrift:'InvoicePaymentExplanation'().

-type route() :: hg_route:payment_route().
-type scores() :: payment_routing:scores().
-type limits() :: payment_routing:limits().
-type route_with_context() :: #{
    route := route(),
    scores := payment_routing:route_scores() | undefined,
    limits := [hg_limiter:turnover_limit_value()] | undefined
}.

-spec get_explanation(st(), hg_invoice_payment:opts()) -> explanation().
get_explanation(
    #st{
        payment = Payment,
        routes = Routes,
        candidate_routes = CandidateRoutes,
        route_scores = RouteScores,
        route_limits = RouteLimits,
        route_choice = Choice,
        routes_exhausted = Exhausted
    },
    Opts
) ->
    case Routes of
        [] ->
            %% If there's no routes even tried, then no explanation can be provided
            throw(#payproc_RouteNotChosen{});
        [_ | AttemptedRoutes] when Exhausted ->
            %% The latest route change only reports the candidates whose limits are rolled
            %% back. Its route wasn't chosen.
            Candidates = gather_candidate_routes(CandidateRoutes, RouteScores) -- AttemptedRoutes,
            #payproc_InvoicePaymentExplanation{
                explained_routes = lists:flatten([
                    maybe_explain_attempted_routes(AttemptedRoutes, RouteScores, RouteLimits),
                    [
                        exhausted_route_explanation(make_route_with_context(Route, RouteScores, RouteLimits))
                     || Route <- Candidates
                    ]
                ]),
                used_varset = gather_varset(Payment, Opts)
            };
        [Route | AttemptedRoutes] when Choice =/= undefined ->
            Candidates = gather_candidate_routes(CandidateRoutes, RouteScores) -- [Route | AttemptedRoutes],
            ChosenRWC = make_route_with_context(Route, RouteScores, RouteLimits),
            #payproc_InvoicePaymentExplanation{
                explained_routes = lists:flatten([
                    (route_explanation(chosen, ChosenRWC, ChosenRWC))#payproc_InvoicePaymentRouteExplanation{
                        rejection_description = chosen_through(Route, Choice)
                    },
                    maybe_explain_attempted_routes(AttemptedRoutes, RouteScores, RouteLimits),
                    [
                        nested_route_explanation(make_route_with_context(Candidate, RouteScores, RouteLimits), Choice)
                     || Candidate <- Candidates
                    ]
                ]),
                used_varset = gather_varset(Payment, Opts),
                choice = Choice
            };
        [Route | AttemptedRoutes] ->
            CandidateRoutesWithoutChosenRoute = exclude_chosen_route_from_candidates(
                gather_candidate_routes(CandidateRoutes, RouteScores),
                Route
            ),
            CandidateRoutesWithoutAttemptedRoutes = exclude_attempted_routes_from_candidates(
                CandidateRoutesWithoutChosenRoute,
                AttemptedRoutes
            ),
            ChosenRWC = make_route_with_context(Route, RouteScores, RouteLimits),
            AttemptedExplanation = maybe_explain_attempted_routes(
                AttemptedRoutes, RouteScores, RouteLimits
            ),
            CandidatesExplanation = maybe_explain_candidate_routes(
                CandidateRoutesWithoutAttemptedRoutes, RouteScores, RouteLimits, ChosenRWC
            ),

            Varset = gather_varset(Payment, Opts),
            #payproc_InvoicePaymentExplanation{
                explained_routes = lists:flatten([
                    route_explanation(chosen, ChosenRWC, ChosenRWC),
                    AttemptedExplanation,
                    CandidatesExplanation
                ]),
                used_varset = Varset
            }
    end.

-spec exclude_chosen_route_from_candidates([route()], route()) -> [route()].
exclude_chosen_route_from_candidates(CandidateRoutes, Route) ->
    CandidateRoutes -- [Route].

-spec exclude_attempted_routes_from_candidates([route()], [route()]) -> [route()].
exclude_attempted_routes_from_candidates(CandidateRoutes, AttemptedRoutes) ->
    CandidateRoutes -- AttemptedRoutes.

-spec gather_candidate_routes([route()] | undefined, scores()) -> [route()].
gather_candidate_routes(CandidateRoutes, RouteScores) when is_list(CandidateRoutes) ->
    lists:foldl(
        fun(Route, Acc) ->
            case lists:member(Route, Acc) of
                true ->
                    Acc;
                false ->
                    Acc ++ [Route]
            end
        end,
        CandidateRoutes,
        maps:keys(RouteScores)
    );
gather_candidate_routes(undefined, RouteScores) ->
    maps:keys(RouteScores).

-spec make_route_with_context(route(), scores(), limits()) -> route_with_context().
make_route_with_context(Route, RouteScores, RouteLimits) ->
    #{
        route => Route,
        scores => hg_maybe:apply(fun(A) -> maps:get(Route, A, undefined) end, RouteScores),
        limits => hg_maybe:apply(fun(A) -> maps:get(Route, A, undefined) end, RouteLimits)
    }.

maybe_explain_attempted_routes([], _RouteScores, _RouteLimits) ->
    [];
maybe_explain_attempted_routes([AttemptedRoute | AttemptedRoutes], RouteScores, RouteLimits) ->
    RouteWithContext = make_route_with_context(AttemptedRoute, RouteScores, RouteLimits),
    [
        route_explanation(attempted, RouteWithContext, RouteWithContext)
        | maybe_explain_attempted_routes(AttemptedRoutes, RouteScores, RouteLimits)
    ].

maybe_explain_candidate_routes([], _RouteScores, _RouteLimits, _ChosenRWC) ->
    [];
maybe_explain_candidate_routes([CandidateRoute | CandidateRoutes], RouteScores, RouteLimits, ChosenRWC) ->
    RouteWithContext = make_route_with_context(CandidateRoute, RouteScores, RouteLimits),
    [
        route_explanation(candidate, RouteWithContext, ChosenRWC)
        | maybe_explain_candidate_routes(CandidateRoutes, RouteScores, RouteLimits, ChosenRWC)
    ].

route_explanation(chosen, RouteWithContext, _ChosenRoute) ->
    #{
        route := Route,
        scores := Scores,
        limits := Limits
    } = RouteWithContext,
    #payproc_InvoicePaymentRouteExplanation{
        route = Route,
        is_chosen = true,
        scores = Scores,
        limits = Limits,
        rejection_description = <<"This route was chosen.">>
    };
route_explanation(attempted, RouteWithContext, _ChosenRoute) ->
    #{
        route := Route,
        scores := Scores,
        limits := Limits
    } = RouteWithContext,
    #payproc_InvoicePaymentRouteExplanation{
        route = Route,
        is_chosen = false,
        scores = Scores,
        limits = Limits,
        rejection_description = <<"This route was attempted, but wasn't succesfull.">>
    };
route_explanation(candidate, RouteWithContext, ChosenRoute) ->
    #{
        route := Route,
        scores := Scores,
        limits := Limits
    } = RouteWithContext,
    #payproc_InvoicePaymentRouteExplanation{
        route = Route,
        is_chosen = false,
        scores = Scores,
        limits = Limits,
        rejection_description = candidate_rejection_explanation(RouteWithContext, ChosenRoute)
    }.

%% A route chosen among nested rulesets was compared level by level with the scores of
%% its level, which differ from its own: a nested ruleset competes with its priority,
%% weight and pin. So the route is explained by the levels it lost on.
exhausted_route_explanation(#{route := Route, scores := Scores, limits := Limits} = RouteWithContext) ->
    Reasons = [
        check_route_blacklisted(RouteWithContext),
        check_route_conditions(normalize_scores(Scores)),
        check_route_limits(genlib:define(Limits, []), <<"">>)
    ],
    #payproc_InvoicePaymentRouteExplanation{
        route = Route,
        is_chosen = false,
        scores = Scores,
        limits = Limits,
        rejection_description = join([
            <<"No route was chosen in the last attempt, every candidate was rejected.">> | Reasons
        ])
    }.

nested_route_explanation(#{route := Route, scores := Scores, limits := Limits} = RouteWithContext, Choice) ->
    Description =
        case lost_levels(Route, Choice) of
            [] ->
                %% Routes rejected before the choice aren't in its levels
                join([
                    <<"This route was rejected before the choice.">>,
                    check_route_blacklisted(RouteWithContext),
                    check_route_conditions(normalize_scores(Scores)),
                    check_route_limits(genlib:define(Limits, []), <<"">>)
                ]);
            Lost ->
                join([explain_lost_level(Level, Option) || {Level, Option} <- Lost])
        end,
    #payproc_InvoicePaymentRouteExplanation{
        route = Route,
        is_chosen = false,
        scores = Scores,
        limits = Limits,
        rejection_description = Description
    }.

%% A terminal reachable through several entries loses on a level of each.
lost_levels(Route, Choice) ->
    [
        {Level, Option}
     || #payproc_RouteChoiceLevel{options = Options} = Level <- Choice,
        #payproc_RouteChoiceOption{route = R, is_chosen = false} = Option <- Options,
        R =:= Route
    ].

explain_lost_level(#payproc_RouteChoiceLevel{path = Path, options = Options}, Option) ->
    [Winner] = [O || #payproc_RouteChoiceOption{is_chosen = true} = O <- Options],
    #payproc_RouteChoiceOption{scores = Scores} = Option,
    #payproc_RouteChoiceOption{scores = WinnerScores} = Winner,
    format("~ts ~ts lost to ~ts. ~ts", [
        describe_level(Path),
        describe_option(Option),
        describe_option(Winner),
        compare_level_scores(normalize_scores(Scores), normalize_scores(WinnerScores))
    ]).

compare_level_scores(Scores, Scores) ->
    <<"Their scores are the same, the earlier one in the ruleset wins.">>;
compare_level_scores(Scores, WinnerScores) when Scores < WinnerScores ->
    check_route_scores_(Scores, WinnerScores);
compare_level_scores(_Scores, _WinnerScores) ->
    <<"No explanation for rejection can be found. Check in with developer.">>.

%% The same terminal may also be chosen inside a ruleset that lost, so the path is followed
%% down from the top level.
chosen_through(_Route, Choice) ->
    case chosen_path([], Choice) of
        [] -> <<"This route was chosen.">>;
        Path -> format("This route was chosen through ~ts.", [describe_path(Path)])
    end.

chosen_path(Path, Choice) ->
    [Chosen] = [
        Ruleset
     || #payproc_RouteChoiceLevel{path = P, options = Options} <- Choice,
        P =:= Path,
        #payproc_RouteChoiceOption{ruleset = Ruleset, is_chosen = true} <- Options
    ],
    case Chosen of
        undefined -> Path;
        Ruleset -> chosen_path(Path ++ [Ruleset], Choice)
    end.

describe_level([]) ->
    <<"At the top level">>;
describe_level(Path) ->
    format("In ~ts", [describe_path(Path)]).

describe_path(Path) ->
    join(<<" > ">>, [describe_ruleset(Ruleset) || Ruleset <- Path]).

describe_option(#payproc_RouteChoiceOption{route = Route, ruleset = undefined}) ->
    format("the candidate ~ts", [describe_route(Route)]);
describe_option(#payproc_RouteChoiceOption{route = Route, ruleset = Ruleset}) ->
    format("~ts with the route ~ts chosen in it", [describe_ruleset(Ruleset), describe_route(Route)]).

describe_ruleset(#payproc_RouteChoiceRuleset{
    ref = #domain_RoutingRulesetRef{id = ID}, name = Name, description = Description, entry = Entry
}) ->
    Label = genlib:define(Name, <<"">>),
    Details = [format("ruleset ~p", [ID]), format("entry ~p", [Entry])] ++ [D || D <- [Description], D =/= undefined],
    format("the ruleset \"~ts\" (~ts)", [Label, join(<<", ">>, Details)]).

describe_route(#domain_PaymentRoute{
    provider = #domain_ProviderRef{id = ProviderID}, terminal = #domain_TerminalRef{id = TerminalID}
}) ->
    format("terminal ~p of provider ~p", [TerminalID, ProviderID]).

join(Parts) ->
    join(<<" ">>, Parts).

join(Separator, Parts) ->
    genlib_string:join(Separator, [P || P <- Parts, P =/= <<"">>]).

%% Conditions that reject a route before the choice.
check_route_conditions(#domain_PaymentRouteScores{availability_condition = 0} = Scores) ->
    check_route_scores_(Scores, undefined);
check_route_conditions(#domain_PaymentRouteScores{conversion_condition = 0} = Scores) ->
    check_route_scores_(Scores, undefined);
check_route_conditions(_) ->
    <<"">>.

normalize_scores(undefined) ->
    undefined;
normalize_scores(#domain_PaymentRouteScores{terminal_affinity = undefined} = Scores) ->
    Scores#domain_PaymentRouteScores{terminal_affinity = 0};
normalize_scores(Scores) ->
    Scores.

candidate_rejection_explanation(#{scores := Scores} = Route, #{scores := ChosenScores} = Chosen) ->
    candidate_rejection_explanation_(
        Route#{scores => normalize_scores(Scores)},
        Chosen#{scores => normalize_scores(ChosenScores)}
    ).

candidate_rejection_explanation_(
    #{scores := undefined, limits := undefined},
    _ChosenRoute
) ->
    <<"Not enough information to make judgement. Payment was done before relevant changes were done.">>;
candidate_rejection_explanation_(
    #{scores := undefined, limits := RouteLimits},
    _ChosenRoute
) ->
    IfEmpty =
        <<"We only know about limits for this route, but no limit",
            " was reached, if you see this message contact developer.">>,
    check_route_limits(RouteLimits, IfEmpty);
candidate_rejection_explanation_(
    #{scores := #domain_PaymentRouteScores{blacklist_condition = 1}} = R,
    _
) ->
    check_route_blacklisted(R);
candidate_rejection_explanation_(
    #{scores := RouteScores, limits := RouteLimits},
    #{scores := ChosenScores}
) when RouteScores =:= ChosenScores ->
    IfEmpty = <<"This route has the same score as the chosen route, but wasn't chosen due to order in ruleset.">>,
    check_route_limits(RouteLimits, IfEmpty);
candidate_rejection_explanation_(
    #{scores := RouteScores, limits := RouteLimits},
    #{scores := ChosenScores}
) when RouteScores > ChosenScores ->
    IfEmpty = <<"No explanation for rejection can be found. Check in with developer.">>,
    check_route_limits(RouteLimits, IfEmpty);
candidate_rejection_explanation_(
    #{scores := RouteScores, limits := RouteLimits} = R,
    #{scores := ChosenScores}
) when RouteScores < ChosenScores ->
    Explanation0 = check_route_blacklisted(R),
    Explanation1 = check_route_scores(RouteScores, ChosenScores),
    Explanation2 = check_route_limits(RouteLimits, <<"">>),
    genlib_string:join(<<" ">>, [Explanation0, Explanation1, Explanation2]).

check_route_limits(RouteLimits, IfEmpty) ->
    case check_route_limits(RouteLimits) of
        [] ->
            IfEmpty;
        Result ->
            genlib_string:join(<<" ">>, Result)
    end.

check_route_limits([]) ->
    [];
check_route_limits([TurnoverLimitValue | Rest]) ->
    case TurnoverLimitValue of
        #payproc_TurnoverLimitValue{
            limit = #domain_TurnoverLimit{
                ref = #domain_LimitConfigRef{id = LimitID},
                upper_boundary = UpperBoundary
            },
            value = Value
        } when Value > UpperBoundary ->
            [
                format(
                    "Limit with id ~p was exceeded with upper_boundary being ~p and limit value being ~p.",
                    [LimitID, UpperBoundary, Value]
                )
                | check_route_limits(Rest)
            ];
        _ ->
            check_route_limits(Rest)
    end.

check_route_scores(Scores, ChosenScores) ->
    check_route_scores_(normalize_scores(Scores), normalize_scores(ChosenScores)).

check_route_scores_(
    #domain_PaymentRouteScores{
        availability_condition = 0,
        availability = Av
    },
    _ChoseScores
) ->
    AvailabilityConfig = maps:get(availability, genlib_app:env(hellgate, fault_detector, #{}), #{}),
    CriticalFailRate = maps:get(critical_fail_rate, AvailabilityConfig, 0.7),
    format(
        "Availability reached critical level with availability of ~p, while threshold is ~p.",
        [1.0 - Av, CriticalFailRate]
    );
check_route_scores_(
    #domain_PaymentRouteScores{
        conversion_condition = 0,
        conversion = Cv
    },
    _ChoseScores
) ->
    ConversionConfig = maps:get(conversion, genlib_app:env(hellgate, fault_detector, #{}), #{}),
    CriticalFailRate = maps:get(critical_fail_rate, ConversionConfig, 0.7),
    format(
        "Conversion reached critical level with conversion of ~p, while threshold is ~p.",
        [1.0 - Cv, CriticalFailRate]
    );
check_route_scores_(
    #domain_PaymentRouteScores{
        terminal_priority_rating = Rating0
    },
    #domain_PaymentRouteScores{
        terminal_priority_rating = Rating1
    }
) when Rating0 < Rating1 ->
    format("Priority of this route was less than in chosen route, where ~p < ~p.", [Rating0, Rating1]);
%% Affinity ranks routes of the same priority
check_route_scores_(
    #domain_PaymentRouteScores{terminal_affinity = A0},
    #domain_PaymentRouteScores{terminal_affinity = A1}
) when is_integer(A0), is_integer(A1), A0 < A1 ->
    <<"This route has a lower terminal affinity rank than the chosen route.">>;
check_route_scores_(
    #domain_PaymentRouteScores{
        route_pin = Pin0
    },
    #domain_PaymentRouteScores{
        route_pin = Pin1
    }
) when Pin0 < Pin1 ->
    format("Pin wasn't the same as in chosen route ~p < ~p.", [Pin0, Pin1]);
check_route_scores_(
    #domain_PaymentRouteScores{
        random_condition = Random0
    },
    #domain_PaymentRouteScores{
        random_condition = Random1
    }
) when Random0 < Random1 ->
    format("Random condition wasn't the same as in chosen route ~p < ~p.", [Random0, Random1]);
check_route_scores_(
    #domain_PaymentRouteScores{
        availability = Av0
    },
    #domain_PaymentRouteScores{
        availability = Av1
    }
) when Av0 < Av1 ->
    format("Avaliability is less than in chosen route ~p < ~p.", [Av0, Av1]);
check_route_scores_(
    #domain_PaymentRouteScores{
        conversion = Cv0
    },
    #domain_PaymentRouteScores{
        conversion = Cv1
    }
) when Cv0 < Cv1 ->
    format("Conversion is less than in chosen route ~p < ~p.", [Cv0, Cv1]);
check_route_scores_(_Scores, _ChosenScores) ->
    <<"No explanation for rejection can be found. Check in with developer.">>.

check_route_blacklisted(#{route := R, scores := #domain_PaymentRouteScores{blacklist_condition = 1}}) ->
    format("Route was blacklisted ~w.", [R]);
check_route_blacklisted(_) ->
    <<"">>.

gather_varset(Payment, Opts) ->
    #domain_InvoicePayment{
        cost = Cost,
        payer = Payer,
        domain_revision = Revision
    } = Payment,
    PartyConfigRef = get_party_config_ref(Opts),
    {#domain_ShopConfigRef{id = ShopID}, #domain_ShopConfig{
        category = Category
    }} = get_shop(Opts, Revision),
    #payproc_Varset{
        category = Category,
        currency = Cost#domain_Cash.currency,
        amount = Cost,
        shop_id = ShopID,
        payment_tool = hg_invoice_payment:get_payer_payment_tool(Payer),
        party_ref = PartyConfigRef
    }.

get_party_config_ref(#{party_config_ref := PartyConfigRef}) ->
    PartyConfigRef.

get_shop(#{invoice := Invoice}, Revision) ->
    #domain_Invoice{shop_ref = ShopConfigRef, party_ref = PartyConfigRef} = Invoice,
    hg_party:get_shop(ShopConfigRef, PartyConfigRef, Revision).

format(Format, Data) ->
    erlang:iolist_to_binary(io_lib:format(Format, Data)).

-ifdef(TEST).

-include_lib("eunit/include/eunit.hrl").

-spec test() -> _.

-define(route(ID), #domain_PaymentRoute{
    provider = #domain_ProviderRef{id = ID}, terminal = #domain_TerminalRef{id = ID}
}).

scores(Priority) ->
    #domain_PaymentRouteScores{
        availability_condition = 1,
        conversion_condition = 1,
        terminal_priority_rating = Priority,
        terminal_affinity = 0,
        route_pin = 0,
        random_condition = 0,
        availability = 1.0,
        conversion = 1.0,
        blacklist_condition = 0
    }.

ruleset(Entry, ID, Name) ->
    #payproc_RouteChoiceRuleset{ref = #domain_RoutingRulesetRef{id = ID}, name = Name, entry = Entry}.

option(ID, Priority, IsChosen) ->
    option(ID, undefined, Priority, IsChosen).

option(ID, Ruleset, Priority, IsChosen) ->
    #payproc_RouteChoiceOption{route = ?route(ID), ruleset = Ruleset, scores = scores(Priority), is_chosen = IsChosen}.

level(Path, Options) ->
    #payproc_RouteChoiceLevel{path = Path, options = Options}.

explain_nested(ID, Priority, Choice) ->
    #payproc_InvoicePaymentRouteExplanation{rejection_description = Description} =
        nested_route_explanation(#{route => ?route(ID), scores => scores(Priority), limits => []}, Choice),
    Description.

%% C1 p3000 · Pool p4000 [C2 p1000, C3 p500]. By its own scores C1 outranks C2, so it is
%% explained by the scores the pool competed with
-spec nested_explanation_test() -> _.
nested_explanation_test() ->
    Pool = ruleset(2, 50, <<"Pool">>),
    Choice = [
        level([], [option(1, 3000, false), option(2, Pool, 4000, true)]),
        level([Pool], [option(2, 1000, true), option(3, 500, false)])
    ],
    ?assertEqual(
        <<"At the top level the candidate terminal 1 of provider 1 lost to the ruleset \"Pool\" (ruleset 50, ",
            "entry 2) with the route terminal 2 of provider 2 chosen in it. Priority of this route was less than ",
            "in chosen route, where 3000 < 4000.">>,
        explain_nested(1, 3000, Choice)
    ),
    ?assertEqual(
        <<"In the ruleset \"Pool\" (ruleset 50, entry 2) the candidate terminal 3 of provider 3 lost to the ",
            "candidate terminal 2 of provider 2. Priority of this route was less than in chosen route, where ",
            "500 < 1000.">>,
        explain_nested(3, 500, Choice)
    ),
    ?assertEqual(
        <<"This route was chosen through the ruleset \"Pool\" (ruleset 50, entry 2).">>,
        chosen_through(?route(2), Choice)
    ),
    ?assertEqual(
        <<"This route was rejected before the choice.">>,
        explain_nested(4, 5000, Choice)
    ).

%% C1 p3000 · Low p1000 [C2] · High p2000 [C2]: a terminal under two entries loses on both
-spec nested_explanation_same_terminal_test() -> _.
nested_explanation_same_terminal_test() ->
    Low = ruleset(2, 10, <<"Shared">>),
    High = ruleset(3, 10, <<"Shared">>),
    Choice = [
        level([], [option(1, 3000, true), option(2, Low, 1000, false), option(2, High, 2000, false)]),
        level([Low], [option(2, 1000, true)]),
        level([High], [option(2, 1000, true)])
    ],
    Description = explain_nested(2, 1000, Choice),
    ?assertMatch({match, [_, _]}, re:run(Description, <<"lost to the candidate terminal 1">>, [global])),
    ?assertMatch({match, _}, re:run(Description, <<"entry 2\\) with .* 1000 < 3000">>)),
    ?assertMatch({match, _}, re:run(Description, <<"entry 3\\) with .* 2000 < 3000">>)).

%% Low p1000 [C1] · C1 p1500: C1 is also chosen inside Low, which lost
-spec chosen_through_top_level_test() -> _.
chosen_through_top_level_test() ->
    Low = ruleset(1, 10, <<"Low">>),
    Choice = [
        level([], [option(1, Low, 1000, false), option(1, 1500, true)]),
        level([Low], [option(1, 1000, true)])
    ],
    ?assertEqual(<<"This route was chosen.">>, chosen_through(?route(1), Choice)).

%% Affinity ranks routes of the same priority only
-spec affinity_after_priority_test() -> _.
affinity_after_priority_test() ->
    Chosen = (scores(2000))#domain_PaymentRouteScores{terminal_affinity = 3},
    ?assertEqual(
        <<"Priority of this route was less than in chosen route, where 1000 < 2000.">>,
        check_route_scores(scores(1000), Chosen)
    ).

-spec exhausted_explanation_test() -> _.
exhausted_explanation_test() ->
    #payproc_InvoicePaymentRouteExplanation{is_chosen = false, rejection_description = Description} =
        exhausted_route_explanation(#{route => ?route(1), scores => undefined, limits => undefined}),
    ?assertEqual(<<"No route was chosen in the last attempt, every candidate was rejected.">>, Description).

-spec legacy_affinity_scores_test_() -> [_].
legacy_affinity_scores_test_() ->
    Old = #domain_PaymentRouteScores{
        availability_condition = 1,
        conversion_condition = 1,
        terminal_priority_rating = 0,
        route_pin = 0,
        random_condition = 0,
        availability = 1.0,
        conversion = 1.0,
        blacklist_condition = 0
    },
    Zero = Old#domain_PaymentRouteScores{terminal_affinity = 0},
    Bound = Zero#domain_PaymentRouteScores{terminal_affinity = 1},
    Priority = Zero#domain_PaymentRouteScores{terminal_priority_rating = 1},
    Ctx = fun(Scores) -> #{scores => Scores, limits => []} end,
    [
        ?_test(
            ?assertEqual(
                candidate_rejection_explanation(Ctx(normalize_scores(A)), Ctx(normalize_scores(B))),
                candidate_rejection_explanation(Ctx(A), Ctx(B)),
                Comment
            )
        )
     || {Comment, A, B} <- [
            {"old vs zero", Old, Zero},
            {"zero vs old", Zero, Old},
            {"old vs bound", Old, Bound},
            {"bound vs old", Bound, Old},
            {"old vs priority", Old, Priority},
            {"priority vs old", Priority, Old}
        ]
    ] ++
        [
            ?_assertEqual(check_route_scores(Zero, Bound), check_route_scores(Old, Bound)),
            ?_assertEqual(check_route_scores(Zero, Priority), check_route_scores(Old, Priority)),
            ?_assertNotEqual(check_route_scores(Old, Bound), check_route_scores(Old, Priority))
        ].

-endif.
