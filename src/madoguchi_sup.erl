-module(madoguchi_sup).
-moduledoc """
Supervises what notification streams depend on: the `pg` scope that groups
them for `madoguchi:notify/2` and `m:madoguchi_slots`, which counts them.
The two restart together (`one_for_all`), and each open stream monitors both
and ends when either goes down, so no stream outlives the state that tracks
it.
""".
-behaviour(supervisor).

-export([start_link/0, init/1]).

-doc false.
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    case supervisor:start_link({local, ?MODULE}, ?MODULE, []) of
        {ok, Pid} -> {ok, Pid};
        ignore -> {error, ignore};
        {error, Reason} -> {error, Reason}
    end.

-doc false.
-spec init([]) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init([]) ->
    Children = [
        #{id => madoguchi_pg, start => {pg, start_link, [madoguchi:scope()]}, type => worker},
        #{id => madoguchi_slots, start => {madoguchi_slots, start_link, []}, type => worker}
    ],
    {ok, {#{strategy => one_for_all, intensity => 5, period => 10}, Children}}.
