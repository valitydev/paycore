-module(hg_terminal_affinity).

-include_lib("damsel/include/dmsl_domain_thrift.hrl").
-include_lib("damsel/include/dmsl_customer_thrift.hrl").

-export([live/3]).
-export([can_bind/2]).
-export([max_failures/1]).

-type affinity() :: dmsl_customer_thrift:'TerminalAffinity'().
-type ttl() :: dmsl_domain_thrift:'RoutingAffinityTtl'() | undefined.

%% Selects the bindings that are live from one particular candidate's point of view:
%% the lifetime comes from its own config, not from that of a neighbour sharing the
%% same provider-terminal pair.
-spec live([affinity()], dmsl_domain_thrift:'RoutingAffinity'() | undefined, integer()) -> [affinity()].
live(Affinities, Config, Now) ->
    lists:keysort(#customer_TerminalAffinity.bind_seq, [
        Affinity
     || Affinity <- Affinities, is_live(Affinity, Config, Now)
    ]).

is_live(Affinity, #domain_RoutingAffinity{ttl = Ttl}, Now) ->
    case Ttl of
        {since_bound, Timeout} when Timeout >= 0 ->
            timestamp(Affinity#customer_TerminalAffinity.bound_at) + Timeout * 1000 > Now;
        {since_last_use, Timeout} when Timeout >= 0 ->
            timestamp(Affinity#customer_TerminalAffinity.last_used_at) + Timeout * 1000 > Now;
        _ ->
            can_bind(Ttl, Now)
    end;
is_live(_Affinity, undefined, _Now) ->
    true.

%% The ttl comes from a ruleset, not from cubasty: a deadline that does not parse and a negative
%% timeout are taken as expired, so the candidate stays usable without stickiness instead of
%% failing routing, or having cubasty reject the bind after the money is committed
-spec can_bind(ttl(), integer()) -> boolean().
can_bind({deadline, Deadline}, Now) ->
    case deadline(Deadline) of
        {ok, Timestamp} -> Timestamp > Now;
        error -> false
    end;
can_bind({Base, Timeout}, _Now) when (Base =:= since_bound orelse Base =:= since_last_use), Timeout < 0 ->
    _ = logger:error("Negative terminal affinity timeout ~p is taken as expired", [Timeout]),
    false;
can_bind(_, _) ->
    true.

%% Like the ttl, max_failures comes from a ruleset. A value cubasty would reject is dropped,
%% so the attempt is still recorded, and failures just don't release the binding.
-spec max_failures(integer() | undefined) -> pos_integer() | undefined.
max_failures(MaxFailures) when is_integer(MaxFailures), MaxFailures >= 1 ->
    MaxFailures;
max_failures(undefined) ->
    undefined;
max_failures(MaxFailures) ->
    _ = logger:error("Terminal affinity max_failures ~p is not positive and is dropped", [MaxFailures]),
    undefined.

deadline(Value) ->
    try
        {ok, timestamp(Value)}
    catch
        error:_ ->
            _ = logger:error("Malformed terminal affinity deadline ~p is taken as passed", [Value]),
            error
    end.

timestamp(Value) ->
    calendar:rfc3339_to_system_time(binary_to_list(Value), [{unit, millisecond}]).

-ifdef(TEST).

-include_lib("eunit/include/eunit.hrl").

-spec test() -> _.

-spec ttl_test_() -> [_].
ttl_test_() ->
    Now = timestamp(<<"2026-01-01T00:01:00Z">>),
    A = #customer_TerminalAffinity{
        provider_ref = #domain_ProviderRef{id = 1},
        terminal_ref = #domain_TerminalRef{id = 1},
        bind_seq = 1,
        bound_at = <<"2026-01-01T00:00:00Z">>,
        last_used_at = <<"2026-01-01T00:00:59Z">>
    },
    B = A#customer_TerminalAffinity{
        terminal_ref = #domain_TerminalRef{id = 2}, bind_seq = 2, bound_at = <<"2026-01-01T00:00:59Z">>
    },
    Routes = fun(Ttl) -> #domain_RoutingAffinity{ttl = Ttl} end,
    [
        ?_assertEqual([A, B], live([B, A], Routes(undefined), Now)),
        ?_assertEqual([B], live([A, B], Routes({since_bound, 60}), Now)),
        ?_assertEqual([], live([A, B], Routes({since_bound, 1}), Now)),
        ?_assertEqual([A, B], live([A, B], Routes({since_last_use, 60}), Now)),
        ?_assertEqual([], live([A, B], Routes({since_last_use, 1}), Now)),
        ?_assertEqual([], live([A, B], Routes({deadline, <<"2026-01-01T00:01:00Z">>}), Now)),
        ?_assertEqual([A, B], live([A, B], Routes({deadline, <<"2026-01-01T00:01:01Z">>}), Now)),
        ?_assertNot(can_bind({deadline, <<"2026-01-01T00:01:00Z">>}, Now)),
        ?_assertNot(can_bind({deadline, <<"not a timestamp">>}, Now)),
        ?_assertEqual([], live([A, B], Routes({deadline, <<"not a timestamp">>}), Now)),
        ?_assertNot(can_bind({since_bound, -1}, Now)),
        ?_assertEqual([], live([A, B], Routes({since_last_use, -1}), Now))
    ].

-endif.
