-module(madoguchi_slots).
-moduledoc """
Counts open notification streams against their limits. `acquire/1` takes a
slot under every key it is given, or none: a stream holds one slot for its
group and one for its peer. The caller is monitored and its slots are freed
when it exits. One process serialises every check, so a burst of requests
cannot pass a limit together.

Refusals are logged at most once per interval, with how many were refused
since the last report; refusals held back are reported when the interval
ends, even if no more come.
""".
-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/0, acquire/1, count/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(LOG_INTERVAL, 10000).

-type state() :: #{
    counts := #{term() => pos_integer()},
    refused := non_neg_integer(),
    full := [term()],
    logged := integer(),
    flush := boolean()
}.

-doc false.
-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc "Take one slot under each `{Key, Max}`, for the calling process, or none.".
-spec acquire([{term(), pos_integer()}]) -> ok | full.
acquire(Limits) ->
    case gen_server:call(?MODULE, {acquire, Limits}) of
        ok -> ok;
        full -> full
    end.

-doc "Slots taken under `Key`.".
-spec count(term()) -> non_neg_integer().
count(Key) ->
    case gen_server:call(?MODULE, {count, Key}) of
        N when is_integer(N), N >= 0 -> N
    end.

-doc false.
-spec init([]) -> {ok, state()}.
init([]) ->
    {ok, #{
        counts => #{},
        refused => 0,
        full => [],
        logged => erlang:monotonic_time(millisecond) - ?LOG_INTERVAL,
        flush => false
    }}.

-doc false.
-spec handle_call(term(), gen_server:from(), state()) -> {reply, term(), state()}.
handle_call({acquire, Limits}, {Pid, _}, #{counts := Counts} = State) when is_list(Limits) ->
    case [Key || {Key, Max} <- Limits, maps:get(Key, Counts, 0) >= Max] of
        [] ->
            Keys = [Key || {Key, _} <- Limits],
            _ = erlang:monitor(process, Pid, [{tag, {'DOWN', Keys}}]),
            {reply, ok, State#{
                counts := maps:merge(Counts, #{K => maps:get(K, Counts, 0) + 1 || K <- Keys})
            }};
        Full ->
            {reply, full, refused(Full, State)}
    end;
handle_call({count, Key}, _From, #{counts := Counts} = State) ->
    {reply, maps:get(Key, Counts, 0), State};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown_call}, State}.

-doc false.
-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, State) ->
    {noreply, State}.

-doc false.
-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({{'DOWN', Keys}, _Ref, process, _Pid, _Reason}, #{counts := Counts} = State) when
    is_list(Keys)
->
    {noreply, State#{counts := release(Keys, Counts)}};
handle_info(flush, #{refused := 0} = State) ->
    {noreply, State#{flush := false}};
handle_info(flush, #{refused := Refused, full := Full, logged := Logged} = State) ->
    Now = erlang:monotonic_time(millisecond),
    case Now - Logged >= ?LOG_INTERVAL of
        true ->
            ?LOG_WARNING(#{event => mcp_stream_limit, refused => Refused, full => Full}),
            {noreply, State#{refused := 0, logged := Now, flush := false}};
        false ->
            _ = erlang:send_after(Logged + ?LOG_INTERVAL - Now, self(), flush),
            {noreply, State}
    end;
handle_info(_Msg, State) ->
    {noreply, State}.

release([], Counts) ->
    Counts;
release([Key | Rest], Counts) ->
    case maps:get(Key, Counts, 0) of
        N when N =< 1 -> release(Rest, maps:remove(Key, Counts));
        N -> release(Rest, Counts#{Key := N - 1})
    end.

refused(Full, #{refused := Refused, logged := Logged, flush := Flush} = State) ->
    Now = erlang:monotonic_time(millisecond),
    case Now - Logged >= ?LOG_INTERVAL of
        true ->
            ?LOG_WARNING(#{event => mcp_stream_limit, refused => Refused + 1, full => Full}),
            State#{refused := 0, logged := Now};
        false when Flush ->
            State#{refused := Refused + 1, full := Full};
        false ->
            _ = erlang:send_after(Logged + ?LOG_INTERVAL - Now, self(), flush),
            State#{refused := Refused + 1, full := Full, flush := true}
    end.
