-module(madoguchi_sup).
-moduledoc "Supervises the `pg` scope that groups open notification streams.".
-behaviour(supervisor).

-export([start_link/0, init/1]).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    case supervisor:start_link({local, ?MODULE}, ?MODULE, []) of
        {ok, Pid} -> {ok, Pid};
        ignore -> {error, ignore};
        {error, Reason} -> {error, Reason}
    end.

-spec init([]) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init([]) ->
    Scope = #{
        id => madoguchi_pg,
        start => {pg, start_link, [madoguchi:scope()]},
        type => worker
    },
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10}, [Scope]}}.
