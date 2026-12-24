-module(madoguchi_beam_process).
-moduledoc """
MCP tool `beam_process_info`: bounded information about one process. It
reports the message queue length, never the messages. See `m:madoguchi_beam`.
""".
-behaviour(madoguchi_tool).

-export([name/0, description/0, input_schema/0, annotations/0, call/1]).

-define(MAX_LINKS, 20).
-define(KEYS, [
    registered_name,
    current_function,
    initial_call,
    status,
    message_queue_len,
    memory,
    heap_size,
    total_heap_size,
    reductions,
    links,
    monitors,
    monitored_by,
    trap_exit,
    group_leader,
    {dictionary, '$ancestors'},
    {dictionary, '$initial_call'}
]).

-doc false.
-spec name() -> binary().
name() -> ~"beam_process_info".

-doc false.
-spec description() -> binary().
description() ->
    ~"Information about one process: current function, initial call, status, message queue length (not its contents), memory, reductions, links, monitors and ancestors. Pass a registered name or a pid like <0.123.0>.".

-doc false.
-spec input_schema() -> map().
input_schema() ->
    #{
        ~"type" => ~"object",
        ~"properties" => #{
            ~"process" => #{
                ~"type" => ~"string",
                ~"description" => ~"A registered name or a local pid such as <0.123.0>."
            }
        },
        ~"required" => [~"process"]
    }.

-doc false.
-spec annotations() -> madoguchi_tool:annotations().
annotations() ->
    #{title => ~"Process info", readOnlyHint => true, openWorldHint => false}.

-doc false.
-spec call(map()) -> {ok, binary()} | {error, binary()}.
call(#{~"process" := Ref}) ->
    case madoguchi_beam:pid(Ref) of
        {ok, Pid} -> info(Pid);
        {error, _} = Error -> Error
    end;
call(_) ->
    {error, ~"process is required"}.

info(Pid) ->
    case process_info(Pid, ?KEYS) of
        Items when is_list(Items) ->
            {ok, madoguchi_beam:render(maps:from_list([{pid, Pid} | [shape(I) || I <- Items]]))};
        undefined ->
            {error, ~"no such process"}
    end.

shape({links, Links}) when is_list(Links) ->
    {links, #{count => length(Links), first => lists:sublist(Links, ?MAX_LINKS)}};
shape({monitors, Monitors}) when is_list(Monitors) ->
    {monitors, length(Monitors)};
shape({monitored_by, By}) when is_list(By) ->
    {monitored_by, length(By)};
shape({{dictionary, '$ancestors'}, Ancestors}) ->
    {ancestors, Ancestors};
shape({{dictionary, '$initial_call'}, Call}) ->
    {proc_lib_initial_call, Call};
shape(Item) ->
    Item.
