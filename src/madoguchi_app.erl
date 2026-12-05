-module(madoguchi_app).
-moduledoc """
Starts the supervisor that owns madoguchi's `pg` scope, through which
`madoguchi:notify/2` reaches open notification streams.
""".
-behaviour(application).

-export([start/2, stop/1]).

-spec start(application:start_type(), term()) -> {ok, pid()} | {error, term()}.
start(_Type, _Args) ->
    madoguchi_sup:start_link().

-spec stop(term()) -> ok.
stop(_State) ->
    ok.
