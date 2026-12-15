-ifndef(__hg_invoice_payment__).
-define(__hg_invoice_payment__, true).

-record(st, {
    activity :: hg_invoice_payment:activity(),
    status_log = [] :: [dmsl_domain_thrift:'InvoicePaymentStatus'()],
    payment :: undefined | hg_invoice_payment:payment(),
    risk_score :: undefined | hg_inspector:risk_score(),
    routes = [] :: [hg_route:payment_route()],
    candidate_routes :: undefined | [hg_route:payment_route()],
    interim_payment_status :: undefined | hg_invoice_payment:payment_status(),
    new_cash :: undefined | hg_cash:cash(),
    new_cash_provided :: undefined | boolean(),
    new_cash_flow :: undefined | hg_cashflow:final_cash_flow(),
    cash_flow :: undefined | hg_cashflow:final_cash_flow(),
    partial_cash_flow :: undefined | hg_cashflow:final_cash_flow(),
    final_cash_flow :: undefined | hg_cashflow:final_cash_flow(),
    trx :: undefined | hg_invoice_payment:trx_info(),
    target :: undefined | hg_invoice_payment:target(),
    sessions = #{} :: #{hg_invoice_payment:session_target_type() => [hg_session:t()]},
    retry_attempts = #{} :: #{hg_invoice_payment:session_target_type() => non_neg_integer()},
    refunds = #{} :: #{hg_invoice_payment:refund_id() => hg_invoice_payment:refund_state()},
    chargebacks = #{} :: #{hg_invoice_payment_chargeback:id() => hg_invoice_payment_chargeback:state()},
    adjustments = [] :: [hg_invoice_payment:adjustment()],
    recurrent_token :: undefined | dmsl_domain_thrift:'Token'(),
    terminal_affinities :: undefined | [dmsl_customer_thrift:'TerminalAffinity'()],
    route_affinity = false :: boolean(),
    affinity_ttl :: dmsl_domain_thrift:'RoutingAffinityTtl'() | undefined,
    affinity_max_failures :: integer() | undefined,
    %% Number of the latest routing attempt. A route change that only reports exhausted
    %% candidates isn't an attempt.
    attempt = 0 :: non_neg_integer(),
    cascade_recurrent_tokens :: undefined | hg_customer_client:cascade_tokens(),
    opts :: undefined | hg_invoice_payment:opts(),
    repair_scenario :: undefined | hg_invoice_repair:scenario(),
    capture_data :: undefined | hg_invoice_payment:capture_data(),
    failure :: undefined | hg_invoice_payment:failure(),
    timings :: undefined | hg_timings:t(),
    allocation :: undefined | hg_allocation:allocation(),
    route_limits = #{} :: payment_routing:limits(),
    route_scores = #{} :: payment_routing:scores(),
    %% How the route of the latest attempt was chosen among nested rulesets.
    route_choice :: undefined | [dmsl_payproc_thrift:'RouteChoiceLevel'()],
    %% The latest route change only reports exhausted candidates: no route was chosen.
    routes_exhausted = false :: boolean(),
    shop_limit_status = undefined :: undefined | initialized | finalized,
    exchange_context :: undefined | hg_invoice_payment:exchange_context()
}).

-record(refund_st, {
    refund :: undefined | hg_invoice_payment:domain_refund(),
    cash_flow :: undefined | hg_cashflow:final_cash_flow(),
    sessions = [] :: [hg_invoice_payment:session()],
    transaction_info :: undefined | hg_invoice_payment:trx_info(),
    failure :: undefined | hg_invoice_payment:failure()
}).

-endif.
