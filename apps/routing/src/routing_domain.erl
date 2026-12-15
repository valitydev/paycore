-module(routing_domain).

-callback compute_ruleset(
    dmsl_domain_thrift:'RoutingRulesetRef'(), map(), hg_route:revision()
) -> {ok, dmsl_payproc_thrift:'ComputedRoutingRuleset'()}.

-callback resolve_terminal(hg_route:terminal_ref(), hg_route:revision()) ->
    {ok, hg_route:provider_ref()}.
