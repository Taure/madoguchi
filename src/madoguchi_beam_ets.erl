-module(madoguchi_beam_ets).
-moduledoc """
MCP tool `beam_ets_tables`: ETS tables on the node, largest first. Table
metadata only, never contents. See `m:madoguchi_beam`.
""".
-behaviour(madoguchi_tool).

-export([name/0, description/0, input_schema/0, annotations/0, call/1]).

-define(LIMIT, 50).
-define(MAX_LIMIT, 1000).

-doc false.
-spec name() -> binary().
name() -> ~"beam_ets_tables".

-doc false.
-spec description() -> binary().
description() ->
    ~"ETS tables on the node, largest memory first: name, type, protection, object count, memory in bytes and owner. Metadata only, never table contents.".

-doc false.
-spec input_schema() -> map().
input_schema() ->
    #{
        ~"type" => ~"object",
        ~"properties" => #{
            ~"limit" => #{
                ~"type" => ~"integer",
                ~"minimum" => 1,
                ~"maximum" => ?MAX_LIMIT,
                ~"description" => ~"How many tables (default 50)."
            }
        }
    }.

-doc false.
-spec annotations() -> madoguchi_tool:annotations().
annotations() ->
    #{title => ~"ETS tables", readOnlyHint => true, openWorldHint => false}.

-doc false.
-spec call(map()) -> {ok, binary()}.
call(Args) ->
    Limit = limit(maps:get(~"limit", Args, ?LIMIT)),
    Word = erlang:system_info(wordsize),
    Tables = lists:reverse(
        lists:sort([{B, L} || {B, L} <- [table(Tab, Word) || Tab <- ets:all()]])
    ),
    Shown = lists:sublist(Tables, Limit),
    Header = io_lib:format("~b tables, showing ~b\nname type protection size bytes owner\n", [
        length(Tables), length(Shown)
    ]),
    {ok, madoguchi_beam:text([Header | [Line || {_, Line} <- Shown, is_binary(Line)]])}.

-spec limit(term()) -> pos_integer().
limit(N) when is_integer(N), N >= 1 -> min(N, ?MAX_LIMIT);
limit(_) -> ?LIMIT.

-spec table(ets:table(), pos_integer()) -> {non_neg_integer(), binary()} | gone.
table(Tab, Word) ->
    case ets:info(Tab) of
        Info when is_list(Info) ->
            Get = maps:from_list(Info),
            Bytes = mem(maps:get(memory, Get, 0), Word),
            Line = madoguchi_beam:text(
                io_lib:format("~tP ~p ~p ~p ~b ~p\n", [
                    maps:get(name, Get, Tab),
                    3,
                    maps:get(type, Get, undefined),
                    maps:get(protection, Get, undefined),
                    maps:get(size, Get, 0),
                    Bytes,
                    maps:get(owner, Get, undefined)
                ])
            ),
            {Bytes, Line};
        _ ->
            gone
    end.

mem(Words, Word) when is_integer(Words), Words >= 0 -> Words * Word;
mem(_, _) -> 0.
