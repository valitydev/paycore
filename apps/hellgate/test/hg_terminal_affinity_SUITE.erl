-module(hg_terminal_affinity_SUITE).

-include("hg_ct_domain.hrl").
-include("hg_ct_invoice.hrl").
-include("invoice_events.hrl").
-include("payment_events.hrl").
-include("hg_invoice_payment.hrl").
-include_lib("damsel/include/dmsl_base_thrift.hrl").
-include_lib("damsel/include/dmsl_customer_thrift.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([init_per_group/2, end_per_group/2]).
-export([email_customer/1, first_and_second_payment/1, prohibition_and_return/1, cascade_and_return/1]).
-export([lower_priority_cascade/1, limit_overflow_and_return/1, disabled_affinity/1, mixed_candidates/1]).
-export([cubasty_failure_init/1, cubasty_failure_routing/1, cubasty_failure_session/1, collector_affinity/1]).
-export([replay/1, hold_capture_order/1, cancelled_hold/1, deleted_customer_capture/1, expired_deadline/1]).
-export([negative_timeout/1, unknown_customer_invoice/1]).
-export([payment_recorded_once/1, cubasty_failure_add_payment/1, failed_payment_adjusted_to_captured/1]).
-export([failed_attempt_binds/1, exhausted_candidates/1, nested_route_explanation/1]).
-export([captured_status/1, held_status/1, failed_status/1, cancelled_status/1, released_after_failures/1]).

-type config() :: hg_ct_helper:config().

-spec all() -> [atom()].
all() ->
    [
        email_customer,
        first_and_second_payment,
        prohibition_and_return,
        cascade_and_return,
        lower_priority_cascade,
        limit_overflow_and_return,
        disabled_affinity,
        mixed_candidates,
        cubasty_failure_init,
        cubasty_failure_routing,
        cubasty_failure_session,
        cubasty_failure_add_payment,
        collector_affinity,
        replay,
        hold_capture_order,
        cancelled_hold,
        deleted_customer_capture,
        expired_deadline,
        negative_timeout,
        unknown_customer_invoice,
        payment_recorded_once,
        failed_payment_adjusted_to_captured,
        failed_attempt_binds,
        exhausted_candidates,
        nested_route_explanation,
        {group, payment_statuses}
    ].

%% Payments are settled in cubasty as in production: cdc_progressor (cdc_notifier's stream)
%% reads invoice machine events from the database WAL and publishes them to Kafka, and
%% cubasty consumes them. It runs in the test node, because hellgate creates the tables it
%% publishes when it starts here.
-spec groups() -> [{atom(), list(), [atom()]}].
groups() ->
    [
        {payment_statuses, [], [
            captured_status,
            held_status,
            failed_status,
            cancelled_status,
            released_after_failures
        ]}
    ].

-define(CDC_SLOT, "cdc_slot_hellgate_test").
-define(CDC_KAFKA_CLIENT, hg_cdc_kafka_client).
-define(CDC_PUBLICATION, "invoice").

%% A failed init_per_group is not followed by end_per_group, so a failed start cleans up
%% after itself: a publication left behind fails the next run.
-spec init_per_group(atom(), config()) -> config().
init_per_group(payment_statuses, C) ->
    ok = create_publication(),
    try start_cdc() of
        ok -> C
    catch
        Class:Reason:Stacktrace ->
            ok = stop_cdc(),
            ok = drop_publication(),
            erlang:raise(Class, Reason, Stacktrace)
    end.

-spec end_per_group(atom(), config()) -> _.
end_per_group(payment_statuses, _C) ->
    ok = stop_cdc(),
    ok = drop_publication().

-spec init_per_suite(config()) -> config().
init_per_suite(C) ->
    C1 = hg_direct_recurrent_tests_SUITE:init_per_suite(C),
    %% Failure scenarios of the dummy provider keep their steps here
    ok = hg_invoice_helper:start_kv_store(cfg(test_sup, C1)),
    ok = op_context:save(op_context:key(hellgate), op_context:create()),
    Provider0 = #domain_Provider{terms = ProvisionTerms} = hg_domain:get({provider, ?prv(1)}),
    ProviderPayments = ProvisionTerms#domain_ProvisionTermSet.payments,
    Provider = Provider0#domain_Provider{
        terms = ProvisionTerms#domain_ProvisionTermSet{
            payments = ProviderPayments#domain_PaymentsProvisionTerms{
                holds = #domain_PaymentHoldsProvisionTerms{lifetime = {value, #domain_HoldLifetime{seconds = 120}}}
            }
        }
    },
    Terminal = hg_domain:get({terminal, ?trm(1)}),
    _ = hg_domain:upsert(
        lists:append([
            [
                {provider, #domain_ProviderObject{ref = ?prv(ID), data = Provider}},
                {terminal, #domain_TerminalObject{
                    ref = ?trm(ID), data = Terminal#domain_Terminal{provider_ref = ?prv(ID)}
                }}
            ]
         || ID <- [1, 2, 3]
        ])
    ),
    set_hold_lifetime(),
    set_attempt_limit(2),
    set_candidates([{1, 50, 0, true}, {2, 50, 0, true}]),
    Revision = hg_domain:head(),
    ok = op_context:cleanup(hellgate),
    [{affinity_revision, Revision} | C1].

-spec end_per_suite(config()) -> _.
end_per_suite(C) ->
    _ = hg_invoice_helper:stop_kv_store(cfg(test_sup, C)),
    hg_direct_recurrent_tests_SUITE:end_per_suite(C).

-spec init_per_testcase(atom(), config()) -> config().
init_per_testcase(Name, C) ->
    C1 = hg_direct_recurrent_tests_SUITE:init_per_testcase(Name, C),
    ok = op_context:save(op_context:key(hellgate), op_context:create()),
    [{email, <<(hg_utils:unique_id())/binary, "@example.test">>} | C1].

-spec end_per_testcase(atom(), config()) -> ok.
end_per_testcase(_Name, C) ->
    lists:foreach(
        fun(Module) ->
            case lists:member(Module, meck:mocked()) of
                true -> meck:unload(Module);
                false -> ok
            end
        end,
        [woody_client, hg_customer_client, hg_limiter, party_client_thrift]
    ),
    _ = hg_domain:reset(cfg(affinity_revision, C)),
    ok = op_context:cleanup(hellgate).

-spec email_customer(config()) -> _.
email_customer(C) ->
    {InvoiceID, PaymentID, Payment, _Events} = pay(C),
    CustomerID = customer_id(Payment),
    ?assertNotEqual(undefined, CustomerID),
    {ok, State} = hg_customer_client:get_by_parent_payment(InvoiceID, PaymentID, cfg(party_config_ref, C)),
    ?assertEqual(CustomerID, (State#customer_CustomerState.customer)#customer_Customer.id).

-spec first_and_second_payment(config()) -> _.
first_and_second_payment(C) ->
    {_, _, First, _} = pay(C),
    ?assertEqual([First#payproc_InvoicePayment.route], history(First)),
    {_, _, Second, _} = pay(C),
    ?assertEqual(customer_id(First), customer_id(Second)),
    ?assertEqual(First#payproc_InvoicePayment.route, Second#payproc_InvoicePayment.route),
    ?assertEqual(history(First), history(Second)).

-spec prohibition_and_return(config()) -> _.
prohibition_and_return(C) ->
    {_, _, First, _} = pay(C),
    A = terminal_id(First),
    prohibit([A]),
    {_, _, Second, _} = pay(C),
    ?assertNotEqual(A, terminal_id(Second)),
    ?assertEqual([First#payproc_InvoicePayment.route, Second#payproc_InvoicePayment.route], history(Second)),
    prohibit([]),
    {_, _, Third, _} = pay(C),
    ?assertEqual(A, terminal_id(Third)).

-spec cascade_and_return(config()) -> _.
cascade_and_return(C) ->
    {_, _, First, _} = pay(C),
    A = terminal_id(First),
    fail_provider(A, true),
    {_, _, Second, Events} = pay(C),
    ?assertNotEqual(A, terminal_id(Second)),
    ?assertEqual(2, length([R || ?route_changed(R) <- Events])),
    ?assertEqual(2, length(history(Second))),
    fail_provider(A, false),
    {_, _, Third, _} = pay(C),
    ?assertEqual(A, terminal_id(Third)).

-spec lower_priority_cascade(config()) -> _.
%% Affinity is compared after priority: a bound terminal with a lower priority is tried
%% after terminals with higher priorities
lower_priority_cascade(C) ->
    set_candidates([{1, 100, 0, true}]),
    _ = pay(C),
    set_candidates([{2, 50, 20, true}, {3, 50, 10, true}, {1, 100, 0, true}]),
    fail_provider(2, true),
    fail_provider(3, true),
    {InvoiceID, PaymentID} = start_payment(C, instant),
    FailedEvents = await_status(InvoiceID, PaymentID, failed, C),
    ?assertEqual([?trm(2), ?trm(3)], [R#domain_PaymentRoute.terminal || ?route_changed(R) <- FailedEvents]),
    set_attempt_limit(3),
    {_, _, Payment, Events} = pay(C),
    ?assertEqual(1, terminal_id(Payment)),
    ?assertEqual([?trm(2), ?trm(3), ?trm(1)], [R#domain_PaymentRoute.terminal || ?route_changed(R) <- Events]).

-spec limit_overflow_and_return(config()) -> _.
limit_overflow_and_return(C) ->
    {_, _, First, _} = pay(C),
    A = First#payproc_InvoicePayment.route,
    ok = meck:new(hg_limiter, [passthrough]),
    ok = meck:expect(hg_limiter, check_limits, [
        {['_', '_', '_', '_', A, '_'], meck:val({error, {limit_overflow, [<<"affinity-limit">>]}, []})},
        {['_', '_', '_', '_', '_', '_'], meck:passthrough()}
    ]),
    {_, _, Second, _} = pay(C),
    ?assertNotEqual(A, Second#payproc_InvoicePayment.route),
    ?assertEqual(2, length(history(Second))),
    ok = meck:unload(hg_limiter),
    {_, _, Third, _} = pay(C),
    ?assertEqual(A, Third#payproc_InvoicePayment.route).

-spec disabled_affinity(config()) -> _.
disabled_affinity(C) ->
    {_, _, First, _} = pay(C),
    BoundRoutes = [First#payproc_InvoicePayment.route],
    ?assertEqual(BoundRoutes, history(First)),
    set_candidates([{1, 50, 0, false}, {2, 50, 0, false}]),
    ok = meck:new(hg_customer_client, [passthrough]),
    {_, _, Second, Events} = pay(C),
    ?assertEqual([false], [
        Decision#payproc_RouteDecisionContext.terminal_affinity
     || ?route_changed(_, _, _, _, Decision) <- Events
    ]),
    ?assertEqual([undefined], [
        Decision#payproc_RouteDecisionContext.affinity_ttl
     || ?route_changed(_, _, _, _, Decision) <- Events
    ]),
    ?assertEqual(0, meck:num_calls(hg_customer_client, get_terminal_affinities, '_')),
    %% The attempt is still recorded, but binds nothing
    ?assertEqual(1, meck:num_calls(hg_customer_client, record_attempt, ['_', '_', '_', 1, '_', undefined])),
    ?assertEqual(1, meck:num_calls(hg_customer_client, record_attempt, '_')),
    ?assertEqual(BoundRoutes, history(Second)),
    ok = meck:unload(hg_customer_client),
    set_candidates([{1, 50, 0, true}, {2, 50, 0, true}]),
    {_, _, Third, _} = pay(C),
    ?assertEqual(terminal_id(First), terminal_id(Third)).

-spec mixed_candidates(config()) -> _.
mixed_candidates(C) ->
    set_candidates([{1, 0, 0, true}, {2, 100, 0, false}]),
    {_, _, First, _} = pay(C),
    ?assertEqual(2, terminal_id(First)),
    ?assertEqual([], history(First)),
    set_candidates([{1, 100, 0, true}, {2, 0, 0, false}]),
    {_, _, Second, _} = pay(C),
    ?assertEqual(1, terminal_id(Second)),
    ?assertEqual([Second#payproc_InvoicePayment.route], history(Second)).

%% cubasty is part of the core: a failure while resolving the Customer fails StartPayment,
%% and no payment is created without one
-spec cubasty_failure_init(config()) -> _.
cubasty_failure_init(C) ->
    InvoiceID = create_invoice(C),
    fail_customer_calls(['FindOrCreateByEmail'], always),
    ?assertException(
        error, _, hg_client_invoicing:start_payment(InvoiceID, payment_params(C, instant), cfg(client, C))
    ),
    ?assert(customer_calls('FindOrCreateByEmail') > 0).

%% A failure while loading the history fails the routing step instead of routing by weights
%% on an empty one; the retried step loads the real history
-spec cubasty_failure_routing(config()) -> _.
cubasty_failure_routing(C) ->
    {_, _, First, _} = pay(C),
    Bound = history(First),
    fail_customer_calls(['GetTerminalAffinities'], once),
    {_, _, Second, Events} = pay(C),
    ?assertEqual(2, customer_calls('GetTerminalAffinities')),
    ?assertEqual([Bound], [routes(A) || ?terminal_affinities_loaded(A) <- Events]),
    ?assertEqual(First#payproc_InvoicePayment.route, Second#payproc_InvoicePayment.route).

%% A failure to record the attempt fails the step before the session starts. The retried
%% step records it, and the binding and the payment are each recorded exactly once.
-spec cubasty_failure_session(config()) -> _.
cubasty_failure_session(C) ->
    fail_customer_calls(['RecordAttempt'], once),
    {InvoiceID, PaymentID, Payment, _} = pay(C),
    ?assertEqual(2, customer_calls('RecordAttempt')),
    ?assertEqual([Payment#payproc_InvoicePayment.route], history(Payment)),
    ?assertEqual([{InvoiceID, PaymentID}], payment_refs(customer_id(Payment), C)).

%% The payment is added in the first step and again on finalization. If the first call
%% fails, the step is retried along with it.
-spec cubasty_failure_add_payment(config()) -> _.
cubasty_failure_add_payment(C) ->
    set_candidates([{1, 50, 0, false}, {2, 50, 0, false}]),
    fail_customer_calls(['AddPayment'], once),
    {InvoiceID, PaymentID, Payment, _} = pay(C),
    ?assertEqual(3, customer_calls('AddPayment')),
    ?assertEqual([{InvoiceID, PaymentID}], payment_refs(customer_id(Payment), C)).

-spec collector_affinity(config()) -> _.
collector_affinity(_C) ->
    op_context:save(
        op_context:key(hellgate), op_context:set_party_client(party_client:create_client(), op_context:create())
    ),
    Affinity = #domain_RoutingAffinity{ttl = {since_bound, 3600}},
    Entry = #payproc_ComputedRoutingEntry{target = {terminal, ?trm(1)}, affinity = Affinity},
    PI = hg_domain:get({payment_institution, ?pinst(1)}),
    #domain_RoutingRules{policies = Policies} = PI#domain_PaymentInstitution.payment_routing_rules,
    ok = meck:new(party_client_thrift, [passthrough]),
    ok = meck:expect(party_client_thrift, compute_routing, fun(Ref, _, _, _, _) ->
        Entries =
            case Ref of
                Policies -> [Entry];
                _ -> []
            end,
        {ok, #payproc_ComputedRoutingRuleset{name = <<"affinity">>, entries = Entries}}
    end),
    #{routes := Routes} = hg_route_collector:get_routes(
        hg_domain:head(),
        #{},
        PI#domain_PaymentInstitution.payment_routing_rules,
        payment_routing:callbacks()
    ),
    ?assert(hg_route_affinity:enabled(Routes)),
    ?assertEqual([Affinity], [hg_route:affinity(R) || R <- Routes]).

-spec replay(config()) -> _.
replay(C) ->
    Affinity = #domain_RoutingAffinity{ttl = {since_bound, 3600}, max_failures = 2},
    set_rules(2, [#domain_RoutingCandidate{terminal = ?trm(1), allowed = {constant, true}, affinity = Affinity}]),
    _ = pay(C),
    {InvoiceID, PaymentID, Payment, Events} = pay(C),
    Opts = #{invoice_id => InvoiceID, timestamp => <<"2026-01-01T00:00:00Z">>},
    State = hg_invoice_payment:collapse_changes(Events, undefined, Opts),
    ?assertEqual(Payment#payproc_InvoicePayment.route, hg_invoice_payment:get_route(State)),
    ?assertMatch([_], State#st.terminal_affinities),
    ?assert(State#st.route_affinity),
    ?assertEqual(State, hg_invoice_payment:collapse_changes(Events, undefined, Opts)),
    {ok, History} = prg_machine:get_history(hg_invoice:namespace(), InvoiceID, undefined, undefined),
    Machine = #{
        namespace => hg_invoice:namespace(),
        id => InvoiceID,
        history => hg_invoice:unmarshal_history(History),
        aux_state => #{}
    },
    {ok, Replayed} = hg_invoice:get_payment(PaymentID, prg_machine:collapse(hg_invoice, Machine)),
    ?assertEqual(State#st.routes, Replayed#st.routes),
    ?assertEqual(State#st.terminal_affinities, Replayed#st.terminal_affinities),
    ?assertEqual(Affinity#domain_RoutingAffinity.ttl, State#st.affinity_ttl),
    ?assertEqual(State#st.affinity_ttl, Replayed#st.affinity_ttl),
    ?assertEqual(Affinity#domain_RoutingAffinity.max_failures, State#st.affinity_max_failures),
    ?assertEqual(State#st.affinity_max_failures, Replayed#st.affinity_max_failures),
    ?assertEqual(1, State#st.attempt),
    ?assertEqual(State#st.attempt, Replayed#st.attempt).

%% A hold binds when its session starts, not on capture, so it comes before a payment
%% made while it was held
-spec hold_capture_order(config()) -> _.
hold_capture_order(C) ->
    set_candidates([{1, 100, 0, true}]),
    {InvoiceID, PaymentID} = start_payment(C, hold),
    _ = await_status(InvoiceID, PaymentID, processed, C),
    set_candidates([{2, 100, 0, true}]),
    {_, _, Instant, _} = pay(C),
    ?assertEqual(2, terminal_id(Instant)),
    ok = hg_client_invoicing:capture_payment(InvoiceID, PaymentID, <<"capture">>, cfg(client, C)),
    _ = await_status(InvoiceID, PaymentID, captured, C),
    ?assertEqual(
        [
            #domain_PaymentRoute{provider = ?prv(1), terminal = ?trm(1)},
            #domain_PaymentRoute{provider = ?prv(2), terminal = ?trm(2)}
        ],
        history(Instant)
    ).

-spec cancelled_hold(config()) -> _.
cancelled_hold(C) ->
    {InvoiceID, PaymentID} = start_payment(C, hold),
    _ = await_status(InvoiceID, PaymentID, processed, C),
    ok = hg_client_invoicing:cancel_payment(InvoiceID, PaymentID, <<"cancel">>, cfg(client, C)),
    _ = await_status(InvoiceID, PaymentID, cancelled, C),
    Payment = hg_client_invoicing:get_payment(InvoiceID, PaymentID, cfg(client, C)),
    %% The attempt was bound when its session started, whatever happens to the payment
    %% later. cubasty counts the cancellation as a failure of that attempt.
    ?assertEqual([Payment#payproc_InvoicePayment.route], history(Payment)),
    ?assertEqual([{InvoiceID, PaymentID}], payment_refs(customer_id(Payment), C)).

%% A Customer deleted between StartPayment and capture doesn't block the payment: there's
%% nowhere to record it, and retrying the step would get the same answer
-spec deleted_customer_capture(config()) -> _.
deleted_customer_capture(C) ->
    {InvoiceID, PaymentID} = start_payment(C, hold),
    _ = await_status(InvoiceID, PaymentID, processed, C),
    Payment = hg_client_invoicing:get_payment(InvoiceID, PaymentID, cfg(client, C)),
    {ok, ok} = hg_woody_wrapper:call(customer_management, 'Delete', {customer_id(Payment)}),
    ok = hg_client_invoicing:capture_payment(InvoiceID, PaymentID, <<"capture">>, cfg(client, C)),
    _ = await_status(InvoiceID, PaymentID, captured, C),
    ?assertEqual([], history(Payment)).

%% An invoice can only be made for a Customer of its own party: an unknown Customer, or one
%% linked to another party, is rejected
-spec unknown_customer_invoice(config()) -> _.
unknown_customer_invoice(C) ->
    OtherPartyRef = #domain_PartyConfigRef{id = hg_utils:unique_id()},
    #customer_Customer{id = OtherPartyCustomerID} = hg_customer_client:create_customer(OtherPartyRef),
    lists:foreach(
        fun(CustomerID) ->
            Params0 = invoice_params(C),
            Params = Params0#payproc_InvoiceParams{
                client_identity = #domain_ClientIdentity{customer_id = CustomerID}
            },
            ?assertMatch(
                {exception, #base_InvalidRequest{errors = [<<"Customer not found">>]}},
                hg_client_invoicing:create(Params, cfg(client, C))
            ),
            ?assertMatch(
                {exception, #payproc_InvoiceNotFound{}},
                hg_client_invoicing:get(Params#payproc_InvoiceParams.id, cfg(client, C))
            )
        end,
        [hg_utils:unique_id(), OtherPartyCustomerID]
    ),
    #customer_Customer{id = PartyCustomerID} = hg_customer_client:create_customer(cfg(party_config_ref, C)),
    Params1 = (invoice_params(C))#payproc_InvoiceParams{
        client_identity = #domain_ClientIdentity{customer_id = PartyCustomerID}
    },
    ?assertMatch(?invoice_state(?invoice(_)), hg_client_invoicing:create(Params1, cfg(client, C))).

%% A failed payment later captured by an adjustment is still recorded for its Customer once
-spec failed_payment_adjusted_to_captured(config()) -> _.
failed_payment_adjusted_to_captured(C) ->
    InvoiceID = create_invoice(C),
    %% Both attempts of the cascade fail
    {PaymentTool, Session} = hg_dummy_provider:make_payment_tool({scenario, [fail, fail]}, ?pmt_sys(<<"visa-ref">>)),
    ?payment_state(?payment(PaymentID)) =
        hg_client_invoicing:start_payment(
            InvoiceID, payment_params(C, instant, {PaymentTool, Session}), cfg(client, C)
        ),
    _ = await_status(InvoiceID, PaymentID, failed, C),
    Payment = hg_client_invoicing:get_payment(InvoiceID, PaymentID, cfg(client, C)),
    CustomerID = customer_id(Payment),
    ?assertNotEqual(undefined, CustomerID),
    %% Added when it started, even though it failed
    ?assertEqual([{InvoiceID, PaymentID}], payment_refs(CustomerID, C)),
    Captured = {captured, #domain_InvoicePaymentCaptured{cost = hg_ct_helper:make_cash(42000, <<"RUB">>)}},
    AdjustmentParams = #payproc_InvoicePaymentAdjustmentParams{
        reason = <<"manual">>,
        scenario =
            {status_change, #domain_InvoicePaymentAdjustmentStatusChange{target_status = Captured}}
    },
    ?adjustment(AdjustmentID, ?adjustment_pending()) =
        hg_client_invoicing:create_payment_adjustment(InvoiceID, PaymentID, AdjustmentParams, cfg(client, C)),
    ok = await_adjustment_captured(InvoiceID, PaymentID, AdjustmentID, C),
    ?assertEqual([{InvoiceID, PaymentID}], payment_refs(CustomerID, C)).

-spec expired_deadline(config()) -> _.
expired_deadline(C) ->
    set_rules(2, [
        #domain_RoutingCandidate{
            terminal = ?trm(1),
            allowed = {constant, true},
            affinity = #domain_RoutingAffinity{ttl = {deadline, <<"2000-01-01T00:00:00Z">>}}
        }
    ]),
    {_, _, Payment, _} = pay(C),
    ?assertEqual([], history(Payment)).

%% A negative timeout in a ruleset is treated as expired: the attempt is recorded without
%% a binding rather than being rejected by cubasty
-spec negative_timeout(config()) -> _.
negative_timeout(C) ->
    set_rules(2, [
        #domain_RoutingCandidate{
            terminal = ?trm(1),
            allowed = {constant, true},
            affinity = #domain_RoutingAffinity{ttl = {since_bound, -1}}
        }
    ]),
    {InvoiceID, PaymentID, Payment, _} = pay(C),
    ?assertEqual([], history(Payment)),
    ?assertEqual([{InvoiceID, PaymentID}], payment_refs(customer_id(Payment), C)).

%% The payment is recorded for the Customer once, with or without a binding. It's added
%% when it starts, again on finalization, and by the attempt record, all idempotently.
-spec payment_recorded_once(config()) -> _.
payment_recorded_once(C) ->
    ok = meck:new(hg_customer_client, [passthrough]),
    {InvoiceID, PaymentID, First, _} = pay(C),
    CustomerID = customer_id(First),
    ?assertEqual([First#payproc_InvoicePayment.route], history(First)),
    ?assertEqual(1, meck:num_calls(hg_customer_client, record_attempt, '_')),
    ?assertEqual(2, meck:num_calls(hg_customer_client, add_payment, '_')),
    ?assertEqual([{InvoiceID, PaymentID}], payment_refs(CustomerID, C)),
    set_candidates([{1, 50, 0, false}, {2, 50, 0, false}]),
    {NextInvoiceID, NextPaymentID, Second, _} = pay(C),
    ?assertEqual(CustomerID, customer_id(Second)),
    ?assertEqual(2, meck:num_calls(hg_customer_client, record_attempt, '_')),
    ?assertEqual(4, meck:num_calls(hg_customer_client, add_payment, '_')),
    ?assertEqual(
        lists:sort([{InvoiceID, PaymentID}, {NextInvoiceID, NextPaymentID}]),
        lists:sort(payment_refs(CustomerID, C))
    ).

%% Every attempt binds when its session starts, including a failed one, so the bindings
%% follow the order of attempts. The route changes carry the attempt numbers.
-spec failed_attempt_binds(config()) -> _.
failed_attempt_binds(C) ->
    set_candidates([{1, 50, 20, true}, {2, 50, 10, true}]),
    fail_provider(1, true),
    {_, _, Payment, Events} = pay(C),
    ?assertEqual(2, terminal_id(Payment)),
    ?assertEqual(
        [{?trm(1), 1}, {?trm(2), 2}],
        [
            {R#domain_PaymentRoute.terminal, Attempt}
         || ?route_changed(R, _, _, _, _, Attempt, undefined) <- Events
        ]
    ),
    ?assertEqual(
        [
            #domain_PaymentRoute{provider = ?prv(1), terminal = ?trm(1)},
            #domain_PaymentRoute{provider = ?prv(2), terminal = ?trm(2)}
        ],
        history(Payment)
    ).

%% A route change that reports exhausted candidates only rolls back the held limits. It
%% isn't an attempt, and nothing is recorded for it.
-spec exhausted_candidates(config()) -> _.
exhausted_candidates(C) ->
    ok = meck:new(hg_customer_client, [passthrough]),
    ok = meck:new(hg_limiter, [passthrough]),
    ok = meck:expect(hg_limiter, check_limits, 6, {error, {limit_overflow, [<<"exhausted">>]}, []}),
    {InvoiceID, PaymentID} = start_payment(C, instant),
    Events = await_status(InvoiceID, PaymentID, failed, C),
    ?assertMatch([_], [R || ?route_changed(R, _, _, _, _, undefined, true) <- Events]),
    ?assertEqual([], [R || ?route_changed(R, _, _, _, _, _, undefined) <- Events]),
    ?assertEqual(0, meck:num_calls(hg_customer_client, record_attempt, '_')),
    %% The route of that change was not chosen
    #payproc_InvoicePaymentExplanation{explained_routes = [_ | _] = Explained} =
        hg_client_invoicing:explain_route(InvoiceID, PaymentID, cfg(client, C)),
    ?assertEqual([], [R || #payproc_InvoicePaymentRouteExplanation{is_chosen = true} = R <- Explained]).

%% C1 p3000 · Pool p4000 [C2 p1000]: by its own priority C1 outranks C2, but it lost to the
%% pool. The explanation is made from the levels of the choice stored in the route change.
-spec nested_route_explanation(config()) -> _.
nested_route_explanation(C) ->
    PI = hg_domain:get({payment_institution, ?pinst(1)}),
    #domain_RoutingRules{policies = Policies} = PI#domain_PaymentInstitution.payment_routing_rules,
    Pool = #payproc_ComputedRoutingRuleset{
        name = <<"Pool">>,
        entries = [#payproc_ComputedRoutingEntry{target = {terminal, ?trm(2)}, priority = 1000}]
    },
    Entries = [
        #payproc_ComputedRoutingEntry{target = {terminal, ?trm(1)}, priority = 3000},
        #payproc_ComputedRoutingEntry{
            target = {ruleset, #payproc_ComputedRoutingTargetRuleset{ref = ?ruleset(50), ruleset = Pool}},
            priority = 4000
        }
    ],
    ok = meck:new(party_client_thrift, [passthrough]),
    ok = meck:expect(party_client_thrift, compute_routing, fun
        (Ref, _, _, _, _) when Ref =:= Policies ->
            {ok, #payproc_ComputedRoutingRuleset{name = <<"Main">>, entries = Entries}};
        (_, _, _, _, _) ->
            {ok, #payproc_ComputedRoutingRuleset{name = <<"Prohibitions">>, entries = []}}
    end),
    {InvoiceID, PaymentID, Payment, Events} = pay(C),
    ?assertEqual(2, terminal_id(Payment)),
    [Choice] = [
        Choice
     || {invoice_payment_route_changed, #payproc_InvoicePaymentRouteChanged{choice = Choice}} <- Events
    ],
    ?assertMatch([#payproc_RouteChoiceLevel{path = []}, #payproc_RouteChoiceLevel{path = [_]}], Choice),
    #payproc_InvoicePaymentExplanation{explained_routes = Explained, choice = Choice} =
        hg_client_invoicing:explain_route(InvoiceID, PaymentID, cfg(client, C)),
    Descriptions =
        #{
            ID => Description
         || #payproc_InvoicePaymentRouteExplanation{
                route = #domain_PaymentRoute{terminal = #domain_TerminalRef{id = ID}},
                rejection_description = Description
            } <- Explained
        },
    ?assertMatch(#{2 := <<"This route was chosen through the ruleset \"Pool\" (ruleset 50, entry 2).">>}, Descriptions),
    ?assertMatch(
        {match, _},
        re:run(maps:get(1, Descriptions), <<"^At the top level the candidate terminal 1 .* 3000 < 4000\\.$">>)
    ).

%% A captured payment succeeds in cubasty
-spec captured_status(config()) -> _.
captured_status(C) ->
    {InvoiceID, PaymentID, Payment, _} = pay(C),
    ?assertEqual(succeeded, await_customer_status(customer_id(Payment), {InvoiceID, PaymentID}, succeeded, C)).

%% A held payment stays pending until it is captured. cubasty receives events in the order
%% they were written, so once a later payment has succeeded there, cubasty has seen the
%% hold as well.
-spec held_status(config()) -> _.
held_status(C) ->
    {HeldInvoiceID, HeldPaymentID} = start_payment(C, hold),
    _ = await_status(HeldInvoiceID, HeldPaymentID, processed, C),
    {InvoiceID, PaymentID, Payment, _} = pay(C),
    CustomerID = customer_id(Payment),
    ?assertEqual(succeeded, await_customer_status(CustomerID, {InvoiceID, PaymentID}, succeeded, C)),
    ?assertEqual(pending, customer_status(CustomerID, {HeldInvoiceID, HeldPaymentID}, C)),
    ok = hg_client_invoicing:capture_payment(HeldInvoiceID, HeldPaymentID, <<"capture">>, cfg(client, C)),
    _ = await_status(HeldInvoiceID, HeldPaymentID, captured, C),
    ?assertEqual(succeeded, await_customer_status(CustomerID, {HeldInvoiceID, HeldPaymentID}, succeeded, C)).

%% A payment failed on every route fails in cubasty
-spec failed_status(config()) -> _.
failed_status(C) ->
    set_candidates([{1, 100, 0, true}]),
    fail_provider(1, true),
    {InvoiceID, PaymentID} = start_payment(C, instant),
    _ = await_status(InvoiceID, PaymentID, failed, C),
    Payment = hg_client_invoicing:get_payment(InvoiceID, PaymentID, cfg(client, C)),
    ?assertEqual(failed, await_customer_status(customer_id(Payment), {InvoiceID, PaymentID}, failed, C)).

%% A cancelled hold fails in cubasty
-spec cancelled_status(config()) -> _.
cancelled_status(C) ->
    {InvoiceID, PaymentID} = start_payment(C, hold),
    _ = await_status(InvoiceID, PaymentID, processed, C),
    ok = hg_client_invoicing:cancel_payment(InvoiceID, PaymentID, <<"cancel">>, cfg(client, C)),
    _ = await_status(InvoiceID, PaymentID, cancelled, C),
    Payment = hg_client_invoicing:get_payment(InvoiceID, PaymentID, cfg(client, C)),
    ?assertEqual(failed, await_customer_status(customer_id(Payment), {InvoiceID, PaymentID}, failed, C)).

%% Once cubasty settles the payment from its events, the failed attempt counts against its
%% terminal. With max_failures of 1 that terminal's binding is released, while the binding
%% to the terminal the payment went through stays.
-spec released_after_failures(config()) -> _.
released_after_failures(C) ->
    set_rules(2, [
        #domain_RoutingCandidate{
            terminal = ?trm(ID),
            allowed = {constant, true},
            weight = 50,
            priority = Priority,
            affinity = #domain_RoutingAffinity{max_failures = 1}
        }
     || {ID, Priority} <- [{1, 20}, {2, 10}]
    ]),
    {_, _, First, _} = pay(C),
    ?assertEqual(1, terminal_id(First)),
    fail_provider(1, true),
    {InvoiceID, PaymentID, Second, _} = pay(C),
    ?assertEqual(2, terminal_id(Second)),
    ?assertEqual(succeeded, await_customer_status(customer_id(Second), {InvoiceID, PaymentID}, succeeded, C)),
    ?assertEqual([Second#payproc_InvoicePayment.route], history(Second)).

cfg(Key, C) -> hg_ct_helper:cfg(Key, C).

payment_refs(CustomerID, C) ->
    {ok, State} = hg_woody_wrapper:call(customer_management, 'Get', {CustomerID, cfg(party_config_ref, C)}),
    [
        {InvoiceID, PaymentID}
     || #customer_PaymentRef{invoice_id = InvoiceID, payment_id = PaymentID} <-
            State#customer_CustomerState.payment_refs
    ].

%% The payment's status in cubasty, or undefined if cubasty doesn't know the payment yet
customer_status(CustomerID, {InvoiceID, PaymentID}, C) ->
    {ok, #customer_CustomerPaymentsResponse{payments = Payments}} =
        hg_woody_wrapper:call(
            customer_management, 'GetPayments', {CustomerID, cfg(party_config_ref, C), 100, undefined}
        ),
    case
        [
            Status
         || #customer_CustomerPayment{invoice_id = I, payment_id = P, status = Status} <- Payments,
            I =:= InvoiceID,
            P =:= PaymentID
        ]
    of
        [Status] -> Status;
        [] -> undefined
    end.

await_customer_status(CustomerID, Ref, Status, C) ->
    await(fun() -> customer_status(CustomerID, Ref, C) end, Status, 60000).

await(Fun, Expected, Timeout) ->
    case Fun() of
        Expected ->
            Expected;
        Other when Timeout =< 0 ->
            Other;
        _ ->
            ok = timer:sleep(250),
            await(Fun, Expected, Timeout - 250)
    end.

%% The publication cdc_progressor reads. As cdc_notifier requires, it's named after the
%% namespace and covers that namespace's processes and events tables.
create_publication() ->
    ok = sql(
        "CREATE PUBLICATION \"" ?CDC_PUBLICATION "\" FOR TABLE \"invoice_processes\", \"invoice_events\""
    ),
    {ok, _, Rows} = epg_pool:query(
        default_pool, "SELECT tablename FROM pg_publication_tables WHERE pubname = $1", [?CDC_PUBLICATION]
    ),
    ?assertEqual([<<"invoice_events">>, <<"invoice_processes">>], lists:sort([T || {T} <- Rows])),
    ok.

%% Drops the replication slot too, or the WAL it retains would stay for every later suite.
%% There is no slot when cdc_progressor never got to make one.
drop_publication() ->
    ok = drop_slot(await_slot_inactive(50)),
    sql("DROP PUBLICATION \"" ?CDC_PUBLICATION "\"").

drop_slot(missing) ->
    ok;
drop_slot(inactive) ->
    {ok, _, _} = epg_pool:query(default_pool, "SELECT pg_drop_replication_slot($1)", [?CDC_SLOT]),
    ok.

%% A slot stays active until its reader disconnects, and an active slot can't be dropped
await_slot_inactive(Attempts) ->
    case epg_pool:query(default_pool, "SELECT active FROM pg_replication_slots WHERE slot_name = $1", [?CDC_SLOT]) of
        {ok, _, []} ->
            missing;
        {ok, _, [{false}]} ->
            inactive;
        {ok, _, [{true}]} when Attempts > 0 ->
            ok = timer:sleep(100),
            await_slot_inactive(Attempts - 1);
        {ok, _, [{true}]} ->
            error({replication_slot_still_active, ?CDC_SLOT})
    end.

sql(Statement) ->
    case epg_pool:query(default_pool, Statement) of
        {ok, _} -> ok;
        {ok, _, _} -> ok
    end.

start_cdc() ->
    {ok, _} = application:ensure_all_started(brod),
    ok = brod:start_client([{"kafka", 9092}], ?CDC_KAFKA_CLIENT, [
        {auto_start_producers, true},
        {default_producer_config, []}
    ]),
    ok = application:set_env(cdc_progressor, streams, #{
        default_db => #{
            ?CDC_SLOT => #{
                invoice => #{
                    kafka_client => ?CDC_KAFKA_CLIENT,
                    eventsink_topic => <<"mg-events-invoice">>,
                    lifecycle_topic => <<"mg-lifecycle-invoice">>
                }
            }
        }
    }),
    {ok, _} = application:ensure_all_started(cdc_progressor),
    ok.

%% Stops whatever start_cdc/0 got to start. The slot reader isn't a child of cdc_progressor,
%% so stopping the application leaves it running.
stop_cdc() ->
    ok = stopped(application:stop(cdc_progressor)),
    ok = stopped(supervisor:terminate_child(epg_connector_sup, ?CDC_SLOT)),
    case lists:keymember(brod, 1, application:which_applications()) of
        true -> brod:stop_client(?CDC_KAFKA_CLIENT);
        false -> ok
    end.

stopped(ok) -> ok;
stopped({error, {not_started, _}}) -> ok;
stopped({error, not_found}) -> ok.

customer_id(#payproc_InvoicePayment{payment = Payment}) -> Payment#domain_InvoicePayment.customer_id.

terminal_id(#payproc_InvoicePayment{route = #domain_PaymentRoute{terminal = #domain_TerminalRef{id = ID}}}) -> ID.

history(Payment) ->
    routes(hg_customer_client:get_terminal_affinities(customer_id(Payment))).

routes(Affinities) ->
    [
        #domain_PaymentRoute{provider = P, terminal = T}
     || #customer_TerminalAffinity{provider_ref = P, terminal_ref = T} <- Affinities
    ].

pay(C) ->
    {InvoiceID, PaymentID} = start_payment(C, instant),
    Events = await_status(InvoiceID, PaymentID, captured, C),
    Payment = hg_client_invoicing:get_payment(InvoiceID, PaymentID, cfg(client, C)),
    ?assertMatch(#payproc_InvoicePayment{payment = #domain_InvoicePayment{status = ?captured()}}, Payment),
    {InvoiceID, PaymentID, Payment, Events}.

start_payment(C, FlowType) ->
    InvoiceID = create_invoice(C),
    ?payment_state(?payment(PaymentID)) =
        hg_client_invoicing:start_payment(InvoiceID, payment_params(C, FlowType), cfg(client, C)),
    {InvoiceID, PaymentID}.

create_invoice(C) ->
    ?invoice_state(?invoice(InvoiceID)) = hg_client_invoicing:create(invoice_params(C), cfg(client, C)),
    InvoiceID.

invoice_params(C) ->
    hg_ct_helper:make_invoice_params(
        cfg(party_config_ref, C),
        cfg(shop_config_ref, C),
        <<"terminal affinity">>,
        genlib_time:unow() + 60,
        hg_ct_helper:make_cash(42000, <<"RUB">>)
    ).

payment_params(C, FlowType) ->
    {{bank_card, Card}, Session} = hg_dummy_provider:make_payment_tool(no_preauth, ?pmt_sys(<<"visa-ref">>)),
    Token = <<(Card#domain_BankCard.token)/binary, "/", (hg_utils:unique_id())/binary>>,
    payment_params(C, FlowType, {{bank_card, Card#domain_BankCard{token = Token}}, Session}).

payment_params(C, FlowType, {{bank_card, Card}, Session}) ->
    Flow =
        case FlowType of
            instant -> {instant, #payproc_InvoicePaymentParamsFlowInstant{}};
            hold -> {hold, #payproc_InvoicePaymentParamsFlowHold{on_hold_expiration = cancel}}
        end,
    #payproc_InvoicePaymentParams{
        flow = Flow,
        make_recurrent = false,
        payer =
            {payment_resource, #payproc_PaymentResourcePayerParams{
                resource = #domain_DisposablePaymentResource{
                    payment_tool = {bank_card, Card},
                    payment_session_id = Session,
                    client_info = #domain_ClientInfo{}
                },
                contact_info = #domain_ContactInfo{email = cfg(email, C)}
            }}
    }.

await_adjustment_captured(InvoiceID, PaymentID, AdjustmentID, C) ->
    case hg_client_invoicing:pull_event(InvoiceID, 12000, cfg(client, C)) of
        {ok, ?invoice_ev(Changes)} ->
            case
                [
                    ok
                 || ?payment_ev(ID, ?adjustment_ev(AdjID, ?adjustment_status_changed(?adjustment_captured(_)))) <-
                        Changes,
                    ID =:= PaymentID,
                    AdjID =:= AdjustmentID
                ]
            of
                [] -> await_adjustment_captured(InvoiceID, PaymentID, AdjustmentID, C);
                [ok | _] -> ok
            end;
        Result ->
            ct:fail({adjustment_timeout, AdjustmentID, Result})
    end.

await_status(InvoiceID, PaymentID, Status, C) ->
    await_status(InvoiceID, PaymentID, Status, C, []).

await_status(InvoiceID, PaymentID, Status, C, Acc) ->
    case hg_client_invoicing:pull_event(InvoiceID, 12000, cfg(client, C)) of
        {ok, ?invoice_ev(Changes)} ->
            Events = [E || ?payment_ev(ID, E) <- Changes, ID =:= PaymentID],
            All = Acc ++ Events,
            case
                lists:any(
                    fun
                        (?payment_status_changed({S, _})) -> S =:= Status;
                        (_) -> false
                    end,
                    Events
                )
            of
                true -> All;
                false -> await_status(InvoiceID, PaymentID, Status, C, All)
            end;
        Result ->
            ct:fail({payment_status_timeout, Status, Result, Acc})
    end.

set_hold_lifetime() ->
    Hierarchy = #domain_TermSetHierarchy{term_set = Terms} = hg_domain:get({term_set_hierarchy, ?trms(1)}),
    Payments = Terms#domain_TermSet.payments,
    Holds = Payments#domain_PaymentsServiceTerms.holds,
    _ = hg_domain:upsert([
        {term_set_hierarchy, #domain_TermSetHierarchyObject{
            ref = ?trms(1),
            data = Hierarchy#domain_TermSetHierarchy{
                term_set = Terms#domain_TermSet{
                    payments = Payments#domain_PaymentsServiceTerms{
                        holds = Holds#domain_PaymentHoldsServiceTerms{
                            lifetime = {value, #domain_HoldLifetime{seconds = 120}}
                        }
                    }
                }
            }
        }}
    ]),
    ok.

set_attempt_limit(Attempts) ->
    Hierarchy = #domain_TermSetHierarchy{term_set = Terms} = hg_domain:get({term_set_hierarchy, ?trms(1)}),
    Payments = Terms#domain_TermSet.payments,
    _ = hg_domain:upsert([
        {term_set_hierarchy, #domain_TermSetHierarchyObject{
            ref = ?trms(1),
            data = Hierarchy#domain_TermSetHierarchy{
                term_set = Terms#domain_TermSet{
                    payments = Payments#domain_PaymentsServiceTerms{
                        attempt_limit = {value, #domain_AttemptLimit{attempts = Attempts}}
                    }
                }
            }
        }}
    ]),
    ok.

set_candidates(Candidates) ->
    set_rules(2, [
        #domain_RoutingCandidate{
            terminal = ?trm(ID),
            allowed = {constant, true},
            weight = Weight,
            priority = Priority,
            affinity =
                case Enabled of
                    true -> #domain_RoutingAffinity{};
                    false -> undefined
                end
        }
     || {ID, Weight, Priority, Enabled} <- Candidates
    ]).

prohibit(IDs) ->
    set_rules(1, [#domain_RoutingCandidate{terminal = ?trm(ID), allowed = {constant, true}} || ID <- IDs]).

set_rules(ID, Candidates) ->
    _ = hg_domain:upsert([
        {routing_rules, #domain_RoutingRulesObject{
            ref = ?ruleset(ID),
            data = #domain_RoutingRuleset{name = <<"terminal affinity">>, decisions = {candidates, Candidates}}
        }}
    ]),
    ok.

fail_provider(ID, Fail) ->
    Provider = hg_domain:get({provider, ?prv(ID)}),
    Proxy = Provider#domain_Provider.proxy,
    Additional =
        case Fail of
            true ->
                #{
                    <<"always_fail">> => <<"preauthorization_failed:card_blocked">>,
                    <<"override">> => <<"affinity_failure">>
                };
            false ->
                #{}
        end,
    _ = hg_domain:upsert([
        {provider, #domain_ProviderObject{
            ref = ?prv(ID),
            data = Provider#domain_Provider{proxy = Proxy#domain_Proxy{additional = Additional}}
        }}
    ]),
    ok.

%% Makes cubasty fail the listed calls, either always or once (like a transient failure)
%% and then answer as usual
-dialyzer({nowarn_function, fail_customer_calls/2}).
fail_customer_calls(Functions, Mode) ->
    Timeout = {woody_error, {internal, resource_unavailable, <<"timeout">>}},
    Failure = meck:exec(fun(_, _, _) -> erlang:error(Timeout) end),
    Result =
        case Mode of
            always -> Failure;
            once -> meck:seq([Failure, meck:passthrough()])
        end,
    ok = meck:new(woody_client, [passthrough]),
    ok = meck:expect(
        woody_client,
        call,
        [{[{'_', Function, '_'}, '_', '_'], Result} || Function <- Functions] ++
            [{['_', '_', '_'], meck:passthrough()}]
    ).

customer_calls(Function) ->
    meck:num_calls(woody_client, call, [{'_', Function, '_'}, '_', '_']).
