-module(madoguchi_beam_module).
-moduledoc """
MCP tool `beam_module_info`: a module's exports and its EEP-48 docs (from
`code:get_doc/1`), or the docs of one function. Does not load the module.
See `m:madoguchi_beam`.
""".
-behaviour(madoguchi_tool).

-export([name/0, description/0, input_schema/0, annotations/0, call/1]).

-define(MODULEDOC_BYTES, 4096).
-define(MAX_NAME, 255).

-doc false.
-spec name() -> binary().
name() -> ~"beam_module_info".

-doc false.
-spec description() -> binary().
description() ->
    ~"A module's exported functions with the first line of each doc, and its module doc; or, with `function`, the full signature and docs of that function. Works for any module on the code path.".

-doc false.
-spec input_schema() -> map().
input_schema() ->
    #{
        ~"type" => ~"object",
        ~"properties" => #{
            ~"module" => #{~"type" => ~"string", ~"description" => ~"Module name, e.g. lists."},
            ~"function" => #{
                ~"type" => ~"string", ~"description" => ~"Optional function name, e.g. keyfind."
            }
        },
        ~"required" => [~"module"]
    }.

-doc false.
-spec annotations() -> madoguchi_tool:annotations().
annotations() ->
    #{title => ~"Module info", readOnlyHint => true, openWorldHint => false}.

-doc false.
-spec call(map()) -> {ok, binary()} | {error, binary()}.
call(#{~"function" := F}) when not is_binary(F); byte_size(F) > ?MAX_NAME ->
    {error, ~"function must be a name of at most 255 bytes"};
call(#{~"module" := Name} = Args) when is_binary(Name) ->
    case module(Name) of
        {ok, Mod} -> describe(Mod, maps:get(~"function", Args, undefined));
        error -> {error, ~"unknown module"}
    end;
call(_) ->
    {error, ~"module is required"}.

%% A name with no atom yet is resolved by reading the module name out of its
%% .beam file, so a caller cannot exhaust the atom table.
module(Name) ->
    case re:run(Name, ~"^[A-Za-z][A-Za-z0-9_@.]{0,254}$", [{capture, none}]) of
        match ->
            try
                {ok, binary_to_existing_atom(Name)}
            catch
                error:badarg -> on_path(Name)
            end;
        nomatch ->
            error
    end.

on_path(Name) ->
    case code:where_is_file(binary_to_list(Name) ++ ".beam") of
        File when is_list(File) ->
            case beam_lib:chunks(File, [exports]) of
                {ok, {Mod, _}} when is_atom(Mod) -> named(Mod, Name);
                _ -> error
            end;
        _ ->
            error
    end.

named(Mod, Name) ->
    case atom_to_binary(Mod) of
        Name -> {ok, Mod};
        _ -> error
    end.

describe(Mod, Function) ->
    case exports(Mod) of
        {ok, Exports} ->
            Docs = docs(Mod),
            Text =
                case Function of
                    F when is_binary(F) -> function(Mod, F, Exports, Docs);
                    _ -> summary(Mod, Exports, Docs)
                end,
            {ok, madoguchi_beam:text(Text)};
        error ->
            {error, ~"unknown module"}
    end.

exports(Mod) ->
    case erlang:module_loaded(Mod) of
        true ->
            {ok, erlang:get_module_info(Mod, exports)};
        false ->
            case code:which(Mod) of
                File when is_list(File) ->
                    case beam_lib:chunks(File, [exports]) of
                        {ok, {_, [{exports, Exports}]}} -> {ok, Exports};
                        _ -> error
                    end;
                _ ->
                    error
            end
    end.

docs(Mod) ->
    case code:get_doc(Mod) of
        {ok, {docs_v1, _, _, _, ModDoc, _, Entries}} -> {text(ModDoc), Entries};
        _ -> {none, []}
    end.

summary(Mod, Exports, {ModDoc, Entries}) ->
    Funs = lists:sort([FA || {F, _} = FA <- Exports, F =/= module_info]),
    [
        io_lib:format("module ~p\n\n", [Mod]),
        case ModDoc of
            none -> "";
            Doc -> [madoguchi_beam:clip(Doc, ?MODULEDOC_BYTES), "\n\n"]
        end,
        "Exports:\n",
        [[io_lib:format("  ~p/~b", [F, A]), first_line(F, A, Entries), "\n"] || {F, A} <- Funs]
    ].

function(Mod, Name, Exports, {_, Entries}) ->
    Arities = lists:sort([A || {F, A} <- Exports, atom_to_binary(F) =:= Name]),
    case Arities of
        [] ->
            io_lib:format("~p exports no function named ~ts\n", [Mod, Name]);
        _ ->
            [entry(Mod, Name, A, Entries) || A <- Arities]
    end.

entry(Mod, Name, Arity, Entries) ->
    case
        [
            E
         || {{function, F, A}, _, _, _, _} = E <- Entries, A =:= Arity, atom_to_binary(F) =:= Name
        ]
    of
        [{_, _, Signature, Doc, _} | _] ->
            [
                io_lib:format("~p:~ts/~b\n", [Mod, Name, Arity]),
                [[S, "\n"] || S <- Signature, is_binary(S)],
                case text(Doc) of
                    none -> "(no docs)\n";
                    Text -> [Text, "\n"]
                end,
                "\n"
            ];
        [] ->
            io_lib:format("~p:~ts/~b\n(no docs)\n\n", [Mod, Name, Arity])
    end.

first_line(F, A, Entries) ->
    case [D || {{function, F1, A1}, _, _, D, _} <- Entries, F1 =:= F, A1 =:= A] of
        [Doc | _] ->
            case text(Doc) of
                none -> "";
                Text -> [" - ", hd(binary:split(Text, ~"\n", [global, trim_all]) ++ [~""])]
            end;
        [] ->
            ""
    end.

text(#{~"en" := Text}) when is_binary(Text) -> Text;
text(_) -> none.
