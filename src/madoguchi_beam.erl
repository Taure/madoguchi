-module(madoguchi_beam).
-moduledoc """
Opt-in tools that let an agent introspect the running BEAM node it is
connected to: the node, supervision trees, processes, recent log events,
module docs and ETS tables. None is registered by default; add them to a
server definition and serve it with `start_http/2`, which binds loopback and
refuses every browser request:

```erlang
Server = #{name => ~"myapp-dev", version => ~"1.0.0", tools => madoguchi_beam:tools()},
{ok, _} = madoguchi_beam:start_http(Server, #{port => 4040}).
```

These tools read live process data and logs, so serve them from development
nodes only.

Two tools are opt-in on top of that. `tools(#{state => true})` adds
`beam_process_state`. `tools(#{eval => true})` adds `beam_eval`, which
evaluates Erlang expressions and refuses to run unless the `madoguchi`
application env `beam_eval` is `true` as well.

Every output is bounded: terms are walked under a node budget and a depth
limit, values under sensitive-looking keys and the node's distribution cookie
are replaced by `'[redacted]'`, and the rendered text is capped at
`max_bytes/0` bytes.
""".

-export([tools/0, tools/1, start_http/2]).
-export([render/1, render/2, scrub/1, redact/1, text/1, clip/2, max_bytes/0]).
-export([pid/1, run/4, eval_enabled/0]).
-export([exec/3]).

-define(MAX_BYTES, 16384).
-define(DEPTH, 12).
-define(BUDGET, 4000).
-define(SCRUB_DEPTH, 20).
-define(MAX_BINARY, 512).
-define(MAX_KEY, 256).
-define(BIG, (1 bsl 1024)).
-define(MIN_SECRET, 6).
-define(MAX_HEAP_WORDS, 16000000).
-define(REDACTED, '[redacted]').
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

-doc "Options for `render/2`: the nesting `depth` and the node `budget`.".
-type render_opts() :: #{depth => pos_integer(), budget => pos_integer()}.
-doc "Options for `tools/1`: `state` adds `beam_process_state`, `eval` adds `beam_eval`.".
-type tool_opts() :: #{eval => boolean(), state => boolean()}.

-export_type([render_opts/0, tool_opts/0]).

-doc "The read-only introspection tools. `beam_process_state` and `beam_eval` are not among them.".
-spec tools() -> [module()].
tools() ->
    [
        madoguchi_beam_node,
        madoguchi_beam_tree,
        madoguchi_beam_process,
        madoguchi_beam_logs,
        madoguchi_beam_module,
        madoguchi_beam_ets
    ].

-doc """
The read-only tools, plus `beam_process_state` when `state => true` and
`beam_eval` when `eval => true`. Listing `beam_eval` is not enough to run it:
the `madoguchi` application env `beam_eval` must be `true` too.
""".
-spec tools(tool_opts()) -> [module()].
tools(Opts) ->
    tools() ++ [madoguchi_beam_state || maps:get(state, Opts, false) =:= true] ++
        [madoguchi_beam_eval || maps:get(eval, Opts, false) =:= true].

-doc """
Serve a server definition over HTTP for introspection: `madoguchi:start_http/2`
with `ip` forced to `{127, 0, 0, 1}`, `allowed_hosts` forced to `loopback` and
`allowed_origins` forced to `[]`, so the listener is reachable only from this
machine, a request naming any other `Host` gets `421`, and every request that
carries an `Origin` header (every browser request, including a DNS-rebinding
one) gets `403`. Command-line MCP clients send no `Origin`.
""".
-spec start_http(madoguchi:server(), madoguchi:http_opts()) -> {ok, pid()} | {error, term()}.
start_http(Server, Opts) ->
    madoguchi:start_http(Server, Opts#{
        ip => {127, 0, 0, 1}, allowed_hosts => loopback, allowed_origins => []
    }).

-doc "Whether the `madoguchi` application env `beam_eval` is `true`.".
-spec eval_enabled() -> boolean().
eval_enabled() ->
    application:get_env(madoguchi, beam_eval) =:= {ok, true}.

-doc """
The cap, in bytes, on any one tool output.

```erlang
1> madoguchi_beam:max_bytes().
16384
```
""".
-spec max_bytes() -> pos_integer().
max_bytes() -> ?MAX_BYTES.

-doc "Render a term as bounded, redacted text. See `render/2`.".
-spec render(term()) -> binary().
render(Term) ->
    render(Term, #{}).

-doc """
Render a term as text. The term is first pruned: at most `budget` nodes are
kept (default 4000), nesting stops at `depth` (default 12), binaries are cut
at 512 bytes, integers over 1024 bits are elided, the value under any map key
or `{Key, Value}` pair whose key looks sensitive (password, secret, token,
cookie, ...) becomes `'[redacted]'`, and so does any atom, binary or string
equal to the node's distribution cookie. The result is capped at
`max_bytes/0` bytes. Key redaction is a best effort: it sees keys, not record
field names or free-form strings.
""".
-spec render(term(), render_opts()) -> binary().
render(Term, Opts) ->
    Depth = maps:get(depth, Opts, ?DEPTH),
    Budget = maps:get(budget, Opts, ?BUDGET),
    {Pruned, _} = prune(Term, Depth, Budget, secrets()),
    text(io_lib:format("~tp", [Pruned], [{chars_limit, ?MAX_BYTES}])).

-doc """
Prune and redact a term the way `render/2` does, at depth 20, but return the
term rather than text. Used on log reports and format arguments.
""".
-spec scrub(term()) -> term().
scrub(Term) ->
    {Pruned, _} = prune(Term, ?SCRUB_DEPTH, ?BUDGET, secrets()),
    Pruned.

-doc """
Convert chardata to a binary capped at `max_bytes/0` bytes, with every
occurrence of the node's distribution cookie replaced.
""".
-spec text(unicode:chardata()) -> binary().
text(Chars) ->
    Bin =
        case unicode:characters_to_binary(Chars) of
            Valid when is_binary(Valid) -> Valid;
            {_, Valid, _} -> <<Valid/binary, "(invalid text cut)">>
        end,
    clip(scrub_text(Bin, secrets()), ?MAX_BYTES).

scrub_text(Bin, []) ->
    Bin;
scrub_text(Bin, [Secret | Rest]) when byte_size(Secret) >= ?MIN_SECRET ->
    scrub_text(binary:replace(Bin, Secret, ~"'[redacted]'", [global]), Rest);
scrub_text(Bin, [_ | Rest]) ->
    scrub_text(Bin, Rest).

-doc """
Replace the values under sensitive-looking keys of a map with
`'[redacted]'`, one level deep. `scrub/1` redacts at every level.

```erlang
1> madoguchi_beam:redact(#{user => <<"bob">>, api_key => <<"k-123">>}).
#{user => <<"bob">>,api_key => '[redacted]'}
```
""".
-spec redact(map()) -> map().
redact(Map) ->
    #{K => redact(K, V) || K := V <- Map}.

redact(K, V) ->
    case sensitive(K) of
        true -> ?REDACTED;
        false -> V
    end.

-doc """
Cut a binary to at most `Max` bytes, on a UTF-8 boundary, marking the cut.

```erlang
1> madoguchi_beam:clip(<<"short">>, 64).
<<"short">>
2> madoguchi_beam:clip(binary:copy(<<"a">>, 40), 32).
<<"aaaaaaaaaaaaaaaa\n...(truncated)">>
```
""".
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
pid(Ref) when is_binary(Ref), byte_size(Ref) =< ?MAX_KEY ->
    case re:run(Ref, ~"^<0\\.[0-9]+\\.[0-9]+>$", [{capture, none}]) of
        match -> local(Ref);
        nomatch -> registered(Ref)
    end;
pid(_) ->
    {error, ~"process must be a registered name or a pid like <0.123.0>"}.

local(Ref) ->
    try list_to_pid(binary_to_list(Ref)) of
        Pid -> alive(Pid)
    catch
        error:badarg -> {error, ~"no such process"}
    end.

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

secrets() ->
    case erlang:is_alive() of
        true -> [atom_to_binary(erlang:get_cookie())];
        false -> []
    end.

prune(_Term, Depth, Budget, _S) when Depth =< 0; Budget =< 0 ->
    {'...', Budget - 1};
prune(Term, _Depth, Budget, S) when is_atom(Term) ->
    {secret(atom_to_binary(Term), Term, S), Budget - 1};
prune(Term, _Depth, Budget, S) when is_binary(Term), byte_size(Term) > ?MAX_BINARY ->
    Part = binary:part(Term, 0, ?MAX_BINARY),
    {secret(Term, <<Part/binary, "...">>, S), Budget - 1};
prune(Term, _Depth, Budget, S) when is_binary(Term) ->
    {secret(Term, Term, S), Budget - 1};
prune(Term, _Depth, Budget, _S) when is_integer(Term), (Term > ?BIG orelse Term < -?BIG) ->
    {~"(integer over 1024 bits)", Budget - 1};
prune(Term, Depth, Budget, S) when is_list(Term) ->
    case string_secret(Term, S) of
        true -> {?REDACTED, Budget - 1};
        false -> list(Term, Depth, Budget - 1, S, [])
    end;
prune(Term, Depth, Budget, S) when is_map(Term) ->
    map(maps:next(maps:iterator(Term)), Depth, Budget - 1, S, []);
prune({Key, Value}, Depth, Budget, S) ->
    case sensitive(Key) of
        true ->
            {PKey, Left} = prune(Key, Depth - 1, Budget - 1, S),
            {{PKey, ?REDACTED}, Left};
        false ->
            tuple({Key, Value}, 1, Depth, Budget - 1, S, [])
    end;
prune(Term, Depth, Budget, S) when is_tuple(Term) ->
    tuple(Term, 1, Depth, Budget - 1, S, []);
prune(Term, _Depth, Budget, _S) ->
    {Term, Budget - 1}.

secret(Bin, Term, S) ->
    case lists:member(Bin, S) of
        true -> ?REDACTED;
        false -> Term
    end.

string_secret(_List, []) ->
    false;
string_secret(List, S) ->
    length_at_most(List, ?MAX_KEY) andalso io_lib:printable_unicode_list(List) andalso
        lists:member(unicode:characters_to_binary(List), S).

length_at_most([], _N) -> true;
length_at_most(_List, 0) -> false;
length_at_most([_ | T], N) -> length_at_most(T, N - 1);
length_at_most(_Tail, _N) -> false.

list([], _Depth, Budget, _S, Acc) ->
    {lists:reverse(Acc), Budget};
list(_Rest, _Depth, Budget, _S, Acc) when Budget =< 0 ->
    {lists:reverse(['...' | Acc]), Budget};
list([H | T], Depth, Budget, S, Acc) ->
    {PH, Left} = prune(H, Depth - 1, Budget, S),
    list(T, Depth, Left, S, [PH | Acc]);
list(Tail, Depth, Budget, S, Acc) ->
    {PTail, Left} = prune(Tail, Depth - 1, Budget, S),
    {lists:reverse(Acc, PTail), Left}.

map(none, _Depth, Budget, _S, Acc) ->
    {maps:from_list(Acc), Budget};
map(_Next, _Depth, Budget, _S, Acc) when Budget =< 0 ->
    {maps:from_list([{'...', '...'} | Acc]), Budget};
map({Key, Value, Iter}, Depth, Budget, S, Acc) ->
    {PKey, Left0} = prune(Key, Depth - 1, Budget, S),
    {PValue, Left} =
        case sensitive(Key) of
            true -> {?REDACTED, Left0 - 1};
            false -> prune(Value, Depth - 1, Left0, S)
        end,
    map(maps:next(Iter), Depth, Left, S, [{PKey, PValue} | Acc]).

tuple(Tuple, I, _Depth, Budget, _S, Acc) when I > tuple_size(Tuple) ->
    {list_to_tuple(lists:reverse(Acc)), Budget};
tuple(_Tuple, _I, _Depth, Budget, _S, Acc) when Budget =< 0 ->
    {list_to_tuple(lists:reverse(['...' | Acc])), Budget};
tuple(Tuple, I, Depth, Budget, S, Acc) ->
    {PElem, Left} = prune(element(I, Tuple), Depth - 1, Budget, S),
    tuple(Tuple, I + 1, Depth, Left, S, [PElem | Acc]).

sensitive(Key) when is_atom(Key) ->
    sensitive(atom_to_binary(Key));
sensitive(Key) when is_binary(Key), byte_size(Key) =< ?MAX_KEY ->
    Lower = string:lowercase(Key),
    is_binary(Lower) andalso binary:match(Lower, patterns()) =/= nomatch;
sensitive(Key) when is_list(Key) ->
    length_at_most(Key, ?MAX_KEY) andalso io_lib:printable_unicode_list(Key) andalso
        sensitive(unicode:characters_to_binary(Key));
sensitive(_) ->
    false.

patterns() ->
    case application:get_env(madoguchi, beam_redact) of
        {ok, Extra} when is_list(Extra) -> ?SENSITIVE ++ [K || K <- Extra, is_binary(K), K =/= ~""];
        _ -> ?SENSITIVE
    end.
