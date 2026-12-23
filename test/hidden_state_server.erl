-module(hidden_state_server).
-behaviour(gen_server).

-export([start/1, init/1, handle_call/3, handle_cast/2, format_status/1]).

start(State) ->
    gen_server:start(?MODULE, State, []).

init(State) -> {ok, State}.

handle_call(_Msg, _From, State) -> {reply, ok, State}.

handle_cast(_Msg, State) -> {noreply, State}.

format_status(Status) ->
    Status#{state => hidden_by_format_status}.
