-module(madoguchi_beam_node).
-moduledoc "MCP tool `beam_node`: an overview of the running node. See `m:madoguchi_beam`.".
-behaviour(madoguchi_tool).

-export([name/0, description/0, input_schema/0, annotations/0, call/1]).

-doc false.
-spec name() -> binary().
name() -> ~"beam_node".

-doc false.
-spec description() -> binary().
description() ->
    ~"Overview of the running BEAM node: OTP release, ERTS version, uptime, memory, process/port/atom counts and limits, schedulers, and the running applications with their versions.".

-doc false.
-spec input_schema() -> map().
input_schema() ->
    #{~"type" => ~"object", ~"properties" => #{}}.

-doc false.
-spec annotations() -> madoguchi_tool:annotations().
annotations() ->
    #{title => ~"Node overview", readOnlyHint => true, openWorldHint => false}.

-doc false.
-spec call(map()) -> {ok, binary()}.
call(_Args) ->
    {Uptime, _} = erlang:statistics(wall_clock),
    Overview = #{
        node => node(),
        otp_release => list_to_binary(erlang:system_info(otp_release)),
        erts => list_to_binary(erlang:system_info(version)),
        uptime_seconds => Uptime div 1000,
        memory_bytes => maps:from_list(erlang:memory()),
        processes => #{
            count => erlang:system_info(process_count), limit => erlang:system_info(process_limit)
        },
        ports => #{
            count => erlang:system_info(port_count), limit => erlang:system_info(port_limit)
        },
        atoms => #{
            count => erlang:system_info(atom_count), limit => erlang:system_info(atom_limit)
        },
        ets_tables => erlang:system_info(ets_count),
        schedulers_online => erlang:system_info(schedulers_online),
        applications => [
            {App, list_to_binary(Vsn)}
         || {App, _, Vsn} <- application:which_applications()
        ]
    },
    {ok, madoguchi_beam:render(Overview)}.
