-module(madoguchi_beam_test_sup).
-behaviour(supervisor).

-export([init/1, worker/0]).

init([]) ->
    Child = #{id => worker, start => {?MODULE, worker, []}},
    {ok, {#{strategy => simple_one_for_one}, [Child]}}.

worker() ->
    {ok, spawn_link(fun() -> timer:sleep(infinity) end)}.
