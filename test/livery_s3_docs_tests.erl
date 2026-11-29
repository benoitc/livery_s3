-module(livery_s3_docs_tests).
-moduledoc """
Check the Erlang code blocks of the documentation.

Every ```` ```erlang ```` block in `README.md`, `CONTRIBUTING.md` and
`docs/*.md` must parse as Erlang expressions, and every call to a
`livery_s3*` or `livery_client` function, or `fun M:F/A` reference to one,
must name a function that is exported with that arity. The blocks are not
run: they need a live store. Run from the project root, as `rebar3 eunit`
does.
""".

-include_lib("eunit/include/eunit.hrl").

docs_test_() ->
    [
        {iolist_to_binary(io_lib:format("~s, block ~b", [File, N])), fun() -> check(Code) end}
     || File <- doc_files(),
        {N, Code} <- erlang_blocks(File)
    ].

%% The docs must hold some Erlang, or the check proves nothing.
blocks_found_test() ->
    ?assert(length(lists:append([erlang_blocks(F) || F <- doc_files()])) > 20).

%% The checker rejects a call to a missing function and a block that does
%% not parse.
checker_test() ->
    ?assertEqual(ok, check("C = livery_s3:new(#{}),\nlivery_s3:get_object(C, B, K)")),
    ?assertError(_, check("livery_s3:no_such_function(C).")),
    ?assertError(_, check("Map = #{...}.")).

doc_files() ->
    Files = ["README.md", "CONTRIBUTING.md" | filelib:wildcard("docs/*.md")],
    [F || F <- Files, filelib:is_regular(F)].

erlang_blocks(File) ->
    {ok, Bin} = file:read_file(File),
    case re:run(Bin, "```erlang\\n(.*?)```", [global, dotall, {capture, all_but_first, list}]) of
        {match, Blocks} -> lists:zip(lists:seq(1, length(Blocks)), [B || [B] <- Blocks]);
        nomatch -> []
    end.

check(Code) ->
    {ok, Tokens, _} = erl_scan:string(Code),
    Forms = split_forms(terminate(Tokens)),
    Calls = lists:append([calls(parse(Form)) || Form <- Forms]),
    Missing = [{M, F, A} || {M, F, A} <- lists:usort(Calls), not exported(M, F, A)],
    ?assertEqual([], Missing).

%% A block may end on an expression without the final dot.
terminate([]) ->
    [];
terminate(Tokens) ->
    case lists:last(Tokens) of
        {dot, _} -> Tokens;
        Last -> Tokens ++ [{dot, element(2, Last)}]
    end.

split_forms(Tokens) ->
    split_forms(Tokens, [], []).

split_forms([], [], Acc) ->
    lists:reverse(Acc);
split_forms([{dot, _} = Dot | Rest], Cur, Acc) ->
    split_forms(Rest, [], [lists:reverse([Dot | Cur]) | Acc]);
split_forms([T | Rest], Cur, Acc) ->
    split_forms(Rest, [T | Cur], Acc).

parse(Form) ->
    case erl_parse:parse_exprs(Form) of
        {ok, Exprs} -> Exprs;
        {error, {Line, Mod, Reason}} -> error({parse_error, Line, Mod:format_error(Reason)})
    end.

%% Remote calls and `fun M:F/A` references to the modules the docs teach.
calls({call, _, {remote, _, {atom, _, M}, {atom, _, F}}, Args} = Node) ->
    checked(M, F, length(Args)) ++ calls(tuple_to_list(Node));
calls({'fun', _, {function, {atom, _, M}, {atom, _, F}, {integer, _, A}}}) ->
    checked(M, F, A);
calls(Node) when is_tuple(Node) ->
    calls(tuple_to_list(Node));
calls(Nodes) when is_list(Nodes) ->
    lists:append([calls(N) || N <- Nodes]);
calls(_) ->
    [].

checked(M, F, A) ->
    case atom_to_list(M) of
        "livery_s3" ++ _ -> [{M, F, A}];
        "livery_client" -> [{M, F, A}];
        _ -> []
    end.

exported(M, F, A) ->
    _ = code:ensure_loaded(M),
    erlang:function_exported(M, F, A).
