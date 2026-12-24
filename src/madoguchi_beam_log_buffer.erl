-module(madoguchi_beam_log_buffer).
-moduledoc """
A bounded in-memory ring buffer of recent log events, read by the
`beam_recent_logs` tool. Not started by default: add it to your own
supervision tree on a development node.

```erlang
madoguchi_beam_log_buffer:child_spec(#{size => 500, level => info})
```

While it runs it owns a public ETS table and a `logger` handler (id
`madoguchi_beam`) that writes each event, formatted on one line and capped at
2048 bytes, into one of `size` slots (default 500, at most 10000). The oldest
event is overwritten first. Report messages and format arguments pass through
`madoguchi_beam:scrub/1` before formatting, so values under sensitive-looking
keys and the distribution cookie are redacted at every level. Stopping the
process removes the handler; a restart after a kill replaces the stale one.

The table is public: any process on the node can read the captured events.
That is fine on a development node and one more reason not to run this
elsewhere.
""".
-behaviour(gen_server).

-export([start_link/0, start_link/1, child_spec/1, recent/2]).
-export([init/1, handle_call/3, handle_cast/2, terminate/2]).
-export([log/2]).

-define(TAB, ?MODULE).
-define(HANDLER, madoguchi_beam).
-define(SIZE, 500).
-define(MAX_SIZE, 10000).
-define(EVENT_BYTES, 2048).

-doc "Buffer options: `size` events kept (default 500, at most 10000) and the lowest `level` captured (default `info`).".
-type opts() :: #{size => pos_integer(), level => logger:level()}.

-export_type([opts/0]).

-doc "Start the buffer with default options.".
-spec start_link() -> gen_server:start_ret().
start_link() ->
    start_link(#{}).

-doc "Start the buffer. `size` is the number of events kept; `level` the lowest level captured (default `info`).".
-spec start_link(opts()) -> gen_server:start_ret().
start_link(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-doc "A child spec for your supervisor.".
-spec child_spec(opts()) -> supervisor:child_spec().
child_spec(Opts) ->
    #{id => ?MODULE, start => {?MODULE, start_link, [Opts]}}.

-doc """
The newest `Limit` events at `MinLevel` or above, oldest first, or
`{error, not_running}` when the buffer is not started.
""".
-spec recent(pos_integer(), logger:level()) -> {ok, [binary()]} | {error, not_running}.
recent(Limit, MinLevel) ->
    case ets:whereis(?TAB) of
        undefined ->
            {error, not_running};
        _ ->
            Rows = ets:select(?TAB, [{{{slot, '_'}, '$1', '$2', '$3'}, [], [{{'$1', '$2', '$3'}}]}]),
            Texts = [
                Text
             || {_, Level, Text} <- lists:sort(rows(Rows)), rank(Level) =< rank(MinLevel)
            ],
            {ok, newest(Texts, length(Texts) - Limit)}
    end.

newest(Texts, Drop) when Drop > 0 -> lists:nthtail(Drop, Texts);
newest(Texts, _) -> Texts.

-spec rows([term()]) -> [{integer(), atom(), binary()}].
rows(Rows) ->
    [{N, Level, Text} || {N, Level, Text} <- Rows, is_integer(N), is_atom(Level), is_binary(Text)].

rank(emergency) -> 0;
rank(alert) -> 1;
rank(critical) -> 2;
rank(error) -> 3;
rank(warning) -> 4;
rank(notice) -> 5;
rank(info) -> 6;
rank(debug) -> 7;
rank(_) -> 8.

-doc false.
-spec init(opts()) -> {ok, #{}} | {stop, term()}.
init(Opts) ->
    process_flag(trap_exit, true),
    Size = max(1, min(maps:get(size, Opts, ?SIZE), ?MAX_SIZE)),
    Level = maps:get(level, Opts, info),
    _ = ets:new(?TAB, [named_table, public, set, {write_concurrency, true}]),
    true = ets:insert(?TAB, {seq, 0}),
    _ = logger:remove_handler(?HANDLER),
    case logger:add_handler(?HANDLER, ?MODULE, #{level => Level, config => #{size => Size}}) of
        ok -> {ok, #{}};
        {error, Reason} -> {stop, Reason}
    end.

-doc false.
-spec handle_call(term(), gen_server:from(), #{}) -> {reply, {error, unknown}, #{}}.
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

-doc false.
-spec handle_cast(term(), #{}) -> {noreply, #{}}.
handle_cast(_Msg, State) ->
    {noreply, State}.

-doc false.
-spec terminate(term(), #{}) -> ok.
terminate(_Reason, _State) ->
    _ = logger:remove_handler(?HANDLER),
    ok.

-doc false.
-spec log(logger:log_event(), logger:handler_config()) -> ok.
log(#{level := Level} = Event, #{config := #{size := Size}}) when is_integer(Size) ->
    try
        N = ets:update_counter(?TAB, seq, 1),
        true =
            is_integer(N) andalso ets:insert(?TAB, {{slot, N rem Size}, N, Level, format(Event)}),
        ok
    catch
        _:_ -> ok
    end;
log(_Event, _Config) ->
    ok.

format(Event) ->
    Config = #{
        single_line => true,
        max_size => ?EVENT_BYTES,
        depth => 20,
        template => [time, " ", level, " ", {pid, [pid, " "], []}, {mfa, [mfa, " "], []}, msg]
    },
    madoguchi_beam:text(logger_formatter:format(scrub(Event), Config)).

scrub(#{msg := {report, Report}} = Event) ->
    case madoguchi_beam:scrub(Report) of
        Scrubbed when is_map(Scrubbed); is_list(Scrubbed) -> Event#{msg := {report, Scrubbed}};
        _ -> Event#{msg := {report, #{report => '[redacted]'}}}
    end;
scrub(#{msg := {Format, Args}} = Event) when is_list(Args) ->
    Event#{msg := {Format, [madoguchi_beam:scrub(A) || A <- Args]}};
scrub(Event) ->
    Event.
