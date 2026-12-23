-module(madoguchi_beam).
-moduledoc """
Opt-in tools that let an agent introspect the running BEAM node it is
connected to: the node, supervision trees, processes, process state, recent
log events, module docs and ETS tables. None is registered by default; add
them to a server definition yourself:

```erlang
Server = #{name => ~"myapp-dev", version => ~"1.0.0", tools => madoguchi_beam:tools()},
{ok, _} = madoguchi:start_http(Server, #{port => 4040, allowed_origins => []}).
```

These tools read live process state and logs, so serve them from development
nodes only, on loopback.

`tools(#{eval => true})` also lists `beam_eval`, which evaluates Erlang
expressions. It refuses to run unless the `madoguchi` application env
`beam_eval` is `true` as well.

Every output is bounded: terms are walked under a node budget and a depth
limit, values under sensitive-looking keys are replaced by `'[redacted]'`, and
the rendered text is capped at `max_bytes/0` bytes.
""".

-export([tools/0, tools/1, render/1, render/2, redact/1, text/1, clip/2, max_bytes/0]).
-export([pid/1, run/4, eval_enabled/0]).
-export([exec/3]).

-define(MAX_BYTES, 16384).
-define(DEPTH, 12).
-define(BUDGET, 4000).
-define(MAX_BINARY, 512).
-define(MAX_HEAP_WORDS, 16000000).
-define(SENSITIVE, [
    ~"password",
    ~"passwd",
    ~"passphrase",
    ~"secret",
    ~"token",
    ~"credential",
    ~"cookie",
    ~"authorization",
    ~"api_key",
    ~"apikey",
    ~"private_key",
    ~"session"
]).

-type render_opts() :: #{depth => pos_integer(), budget => pos_integer()}.

-export_type([render_opts/0]).

-doc "The read-only introspection tools. `beam_eval` is not among them.".
-spec tools() -> [module()].
tools() ->
    [
        madoguchi_beam_node,
        madoguchi_beam_tree,
        madoguchi_beam_process,
        madoguchi_beam_state,
        madoguchi_beam_logs,
        madoguchi_beam_module,
        madoguchi_beam_ets
    ].

-doc """
The read-only tools, plus `beam_eval` when `eval => true`. Listing `beam_eval`
is not enough to run it: the `madoguchi` application env `beam_eval` must be
`true` too.
""".
-spec tools(#{eval => boolean()}) -> [module()].
tools(#{eval := true}) -> tools() ++ [madoguchi_beam_eval];
tools(_) -> tools().

-doc "Whether the `madoguchi` application env `beam_eval` is `true`.".
-spec eval_enabled() -> boolean().
eval_enabled() ->
    application:get_env(madoguchi, beam_eval) =:= {ok, true}.

-doc "The cap, in bytes, on any one tool output.".
-spec max_bytes() -> pos_integer().
max_bytes() -> ?MAX_BYTES.

-doc "Render a term as bounded, redacted text. See `render/2`.".
-spec render(term()) -> binary().
render(Term) ->
    render(Term, #{}).

-doc """
Render a term as text. The term is first pruned: at most `budget` nodes are
kept (default 4000), nesting stops at `depth` (default 12), binaries are cut
at 512 bytes, and the value under any map key or `{Key, Value}` pair whose key
looks sensitive (password, secret, token, cookie, ...) becomes
`'[redacted]'`. The result is capped at `max_bytes/0` bytes. Redaction is a
best effort: it sees keys, not record field names or free-form strings.
""".
-spec render(term(), render_opts()) -> binary().
render(Term, Opts) ->
    Depth = maps:get(depth, Opts, ?DEPTH),
    Budget = maps:get(budget, Opts, ?BUDGET),
    {Pruned, _} = prune(Term, Depth, Budget),
    text(io_lib:format("~tp", [Pruned], [{chars_limit, ?MAX_BYTES}])).

-doc "Convert chardata to a binary capped at `max_bytes/0` bytes.".
-spec text(unicode:chardata()) -> binary().
text(Chars) ->
    case unicode:characters_to_binary(Chars) of
        Bin when is_binary(Bin) -> clip(Bin, ?MAX_BYTES);
        {_, Valid, _} -> clip(<<Valid/binary, "(invalid text cut)">>, ?MAX_BYTES)
    end.

-doc """
Replace the values under sensitive-looking keys of a map with
`'[redacted]'`, one level deep. `render/2` redacts at every level.
""".
-spec redact(map()) -> map().
redact(Map) ->
    #{K => redact(K, V) || K := V <- Map}.

redact(K, V) ->
    case sensitive(K) of
        true -> '[redacted]';
        false -> V
    end.

-doc "Cut a binary to at most `Max` bytes, on a UTF-8 boundary, marking the cut.".
-spec clip(binary(), pos_integer()) -> binary().
clip(Bin, Max) when byte_size(Bin) =< Max ->
    Bin;
clip(Bin, Max) ->
    Cut = utf8_cut(Bin, Max - 16),
    <<Cut/binary, "\n...(truncated)">>.

utf8_cut(_Bin, Max) when Max =< 0 ->
    <<>>;
utf8_cut(Bin, Max) ->
    Part = binary:part(Bin, 0, Max),
    case unicode:characters_to_binary(Part) of
        Valid when is_binary(Valid) -> Valid;
        _ -> utf8_cut(Bin, Max - 1)
    end.

-doc """
Resolve a process reference from a tool argument: a registered name or a
local pid written as `<0.N.M>`. Never creates an atom.
""".
-spec pid(term()) -> {ok, pid()} | {error, binary()}.
pid(Ref) when is_binary(Ref) ->
    case re:run(Ref, ~"^<0\\.[0-9]+\\.[0-9]+>$", [{capture, none}]) of
        match -> alive(list_to_pid(binary_to_list(Ref)));
        nomatch -> registered(Ref)
    end;
pid(_) ->
    {error, ~"process must be a registered name or a pid like <0.123.0>"}.

registered(Name) ->
    try binary_to_existing_atom(Name) of
        Atom ->
            case whereis(Atom) of
                Pid when is_pid(Pid) -> {ok, Pid};
                _ -> {error, ~"no process is registered under that name"}
            end
    catch
        error:badarg -> {error, ~"no process is registered under that name"}
    end.

alive(Pid) ->
    case is_process_alive(Pid) of
        true -> {ok, Pid};
        false -> {error, ~"no such process"}
    end.

-doc """
Apply `M:F(A)` in a separate, unlinked process with a heap cap, and wait at
most `Timeout` ms. A process that runs over is killed. The caller's heap never
holds more than the result.
""".
-spec run(module(), atom(), [term()], pos_integer()) ->
    {ok, term()} | {error, timeout | too_large | {crashed, term()}}.
run(M, F, A, Timeout) ->
    Heap = #{size => ?MAX_HEAP_WORDS, kill => true, error_logger => false},
    {Pid, Ref} = spawn_opt(?MODULE, exec, [M, F, A], [monitor, {max_heap_size, Heap}]),
    receive
        {'DOWN', Ref, process, Pid, {?MODULE, Result}} -> {ok, Result};
        {'DOWN', Ref, process, Pid, killed} -> {error, too_large};
        {'DOWN', Ref, process, Pid, Reason} -> {error, {crashed, Reason}}
    after Timeout ->
        exit(Pid, kill),
        receive
            {'DOWN', Ref, process, Pid, _} -> ok
        end,
        {error, timeout}
    end.

-doc false.
-spec exec(module(), atom(), [term()]) -> no_return().
exec(M, F, A) ->
    exit({?MODULE, apply(M, F, A)}).

prune(_Term, Depth, Budget) when Depth =< 0; Budget =< 0 ->
    {'...', Budget - 1};
prune(Term, _Depth, Budget) when is_binary(Term), byte_size(Term) > ?MAX_BINARY ->
    Part = binary:part(Term, 0, ?MAX_BINARY),
    {<<Part/binary, "...">>, Budget - 1};
prune(Term, Depth, Budget) when is_list(Term) ->
    list(Term, Depth, Budget - 1, []);
prune(Term, Depth, Budget) when is_map(Term) ->
    map(maps:next(maps:iterator(Term)), Depth, Budget - 1, []);
prune({Key, Value}, Depth, Budget) ->
    case sensitive(Key) of
        true ->
            {PKey, Left} = prune(Key, Depth - 1, Budget - 1),
            {{PKey, '[redacted]'}, Left};
        false ->
            tuple({Key, Value}, 1, Depth, Budget - 1, [])
    end;
prune(Term, Depth, Budget) when is_tuple(Term) ->
    tuple(Term, 1, Depth, Budget - 1, []);
prune(Term, _Depth, Budget) ->
    {Term, Budget - 1}.

list([], _Depth, Budget, Acc) ->
    {lists:reverse(Acc), Budget};
list(_Rest, _Depth, Budget, Acc) when Budget =< 0 ->
    {lists:reverse(['...' | Acc]), Budget};
list([H | T], Depth, Budget, Acc) ->
    {PH, Left} = prune(H, Depth - 1, Budget),
    list(T, Depth, Left, [PH | Acc]);
list(Tail, Depth, Budget, Acc) ->
    {PTail, Left} = prune(Tail, Depth - 1, Budget),
    {lists:reverse(Acc, PTail), Left}.

map(none, _Depth, Budget, Acc) ->
    {maps:from_list(Acc), Budget};
map(_Next, _Depth, Budget, Acc) when Budget =< 0 ->
    {maps:from_list([{'...', '...'} | Acc]), Budget};
map({Key, Value, Iter}, Depth, Budget, Acc) ->
    {PKey, Left0} = prune(Key, Depth - 1, Budget),
    {PValue, Left} =
        case sensitive(Key) of
            true -> {'[redacted]', Left0 - 1};
            false -> prune(Value, Depth - 1, Left0)
        end,
    map(maps:next(Iter), Depth, Left, [{PKey, PValue} | Acc]).

tuple(Tuple, I, _Depth, Budget, Acc) when I > tuple_size(Tuple) ->
    {list_to_tuple(lists:reverse(Acc)), Budget};
tuple(_Tuple, _I, _Depth, Budget, Acc) when Budget =< 0 ->
    {list_to_tuple(lists:reverse(['...' | Acc])), Budget};
tuple(Tuple, I, Depth, Budget, Acc) ->
    {PElem, Left} = prune(element(I, Tuple), Depth - 1, Budget),
    tuple(Tuple, I + 1, Depth, Left, [PElem | Acc]).

sensitive(Key) when is_atom(Key) ->
    sensitive(atom_to_binary(Key));
sensitive(Key) when is_binary(Key), byte_size(Key) =< 256 ->
    Lower = string:lowercase(Key),
    is_binary(Lower) andalso binary:match(Lower, patterns()) =/= nomatch;
sensitive(_) ->
    false.

patterns() ->
    case application:get_env(madoguchi, beam_redact) of
        {ok, Extra} when is_list(Extra) -> ?SENSITIVE ++ [K || K <- Extra, is_binary(K), K =/= ~""];
        _ -> ?SENSITIVE
    end.
