-module(madoguchi_beam_tree).
-moduledoc """
MCP tool `beam_supervision_tree`: the supervision tree of a running
application, as indented text. See `m:madoguchi_beam`.
""".
-behaviour(madoguchi_tool).

-export([name/0, description/0, input_schema/0, annotations/0, call/1]).
-export([walk/2]).

-define(DEPTH, 4).
-define(MAX_DEPTH, 8).
-define(MAX_CHILDREN, 25).
-define(MAX_LISTED, 1000).
-define(TIMEOUT, 5000).

-doc false.
-spec name() -> binary().
name() -> ~"beam_supervision_tree".

-doc false.
-spec description() -> binary().
description() ->
    ~"Supervision tree of a running OTP application: each child's type, id, pid and registered name. Supervisors with many children list the first 25.".

-doc false.
-spec input_schema() -> map().
input_schema() ->
    #{
        ~"type" => ~"object",
        ~"properties" => #{
            ~"application" => #{~"type" => ~"string", ~"description" => ~"Application name."},
            ~"depth" => #{
                ~"type" => ~"integer",
                ~"minimum" => 1,
                ~"maximum" => ?MAX_DEPTH,
                ~"description" => ~"Levels below the top supervisor (default 4)."
            }
        },
        ~"required" => [~"application"]
    }.

-doc false.
-spec annotations() -> madoguchi_tool:annotations().
annotations() ->
    #{title => ~"Supervision tree", readOnlyHint => true, openWorldHint => false}.

-doc false.
-spec call(map()) -> {ok, binary()} | {error, binary()}.
call(#{~"application" := Name} = Args) when is_binary(Name) ->
    Depth = depth(maps:get(~"depth", Args, ?DEPTH)),
    case top(Name) of
        {ok, Sup} -> tree(Sup, Depth);
        {error, _} = Error -> Error
    end;
call(_) ->
    {error, ~"application is required"}.

depth(D) when is_integer(D), D >= 1 -> min(D, ?MAX_DEPTH);
depth(_) -> ?DEPTH.

top(Name) ->
    Running = [App || {App, _, _} <- application:which_applications()],
    case [App || App <- Running, atom_to_binary(App) =:= Name] of
        [App] ->
            case application:get_supervisor(App) of
                {ok, Sup} when is_pid(Sup) -> {ok, Sup};
                _ -> {error, ~"application has no supervisor (a library application?)"}
            end;
        [] ->
            {error, ~"application is not running"}
    end.

tree(Sup, Depth) ->
    case madoguchi_beam:run(?MODULE, walk, [Sup, Depth], ?TIMEOUT) of
        {ok, Text} when is_binary(Text) -> {ok, Text};
        {ok, _} -> {error, ~"could not walk the supervision tree"};
        {error, timeout} -> {error, ~"timed out walking the supervision tree"};
        {error, _} -> {error, ~"could not walk the supervision tree"}
    end.

-doc false.
-spec walk(pid(), pos_integer()) -> binary().
walk(Sup, Depth) ->
    Lines = [line(0, supervisor, label(Sup), Sup) | children(Sup, 1, Depth)],
    madoguchi_beam:text(Lines).

children(_Sup, Level, Depth) when Level > Depth ->
    [];
children(Sup, Level, Depth) ->
    try count(supervisor:count_children(Sup)) of
        N when N > ?MAX_LISTED ->
            [[indent(Level), io_lib:format("(~b children, not listed)\n", [N])]];
        _ ->
            {Shown, Rest} = take(supervisor:which_children(Sup), ?MAX_CHILDREN),
            [child(C, Level, Depth) || C <- Shown] ++ more(Level, length(Rest))
    catch
        _:_ -> [[indent(Level), "(not responding)\n"]]
    end.

count(Counts) ->
    lists:sum([
        N
     || {Kind, N} <- Counts, Kind =:= workers orelse Kind =:= supervisors, is_integer(N)
    ]).

take(List, N) when length(List) =< N -> {List, []};
take(List, N) -> lists:split(N, List).

more(_Level, 0) -> [];
more(Level, N) -> [[indent(Level), io_lib:format("... ~b more\n", [N])]].

child({Id, Pid, supervisor, _}, Level, Depth) when is_pid(Pid) ->
    [line(Level, supervisor, Id, Pid) | children(Pid, Level + 1, Depth)];
child({Id, Pid, Type, _}, Level, _Depth) ->
    line(Level, Type, Id, Pid).

line(Level, Type, Id, Pid) ->
    [indent(Level), io_lib:format("~p ~tP ~p~ts\n", [Type, Id, 4, Pid, registered(Pid)])].

label(Pid) ->
    case process_info(Pid, registered_name) of
        {registered_name, Name} -> Name;
        _ -> Pid
    end.

registered(Pid) when is_pid(Pid) ->
    case process_info(Pid, registered_name) of
        {registered_name, Name} -> io_lib:format(" (~p)", [Name]);
        _ -> ""
    end;
registered(_) ->
    "".

indent(Level) ->
    lists:duplicate(Level * 2, $\s).
