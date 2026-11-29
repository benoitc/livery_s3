%% SPDX-License-Identifier: Apache-2.0
%% Copyright 2026 Benoit Chesneau
-module(livery_s3_sigv4).
-moduledoc """
AWS Signature Version 4 for S3, as a `livery_client` layer.

Used three ways:

* As the innermost client layer (`call/3`): it derives the payload hash, sets
  `host`/`x-amz-date`/`x-amz-content-sha256` (and `x-amz-security-token` when a
  session token is configured), signs `host` plus every `x-amz-*` header, and
  adds the `authorization` header before handing the request to the transport.
  An anonymous client's requests pass through unsigned.
* As a presigner (`presigned_url/8`): query-string signing for time-limited
  GET/PUT URLs, with `UNSIGNED-PAYLOAD` and `host` as the only signed header.
* As a POST policy signer (`presigned_post/7`): the form fields a browser sends
  to upload straight to a bucket, under a signed policy that limits what it may
  upload.

The pure `authorization/1` primitive computes a signature from explicit inputs;
it is exercised against AWS's published S3 worked examples in the tests.
""".

-include("livery_s3.hrl").

-export([call/3]).
-export([authorization/1]).
-export([presigned_url/8]).
-export([presigned_post/7, post_signature/4]).
-export([now_timestamps/0]).

-type sign_input() :: #{
    method := binary(),
    path := binary(),
    query := binary(),
    headers := [{binary(), binary()}],
    payload_hash := binary(),
    secret := binary(),
    region := binary(),
    service := binary(),
    datetime := binary(),
    date := binary(),
    %% Required by authorization/1; sign/1 and presign do not use it.
    access_key_id => binary()
}.

%%====================================================================
%% Client layer
%%====================================================================

-doc "Sign the request, then hand it to the next layer.".
-spec call(livery_client:request(), livery_client:next(), #s3_config{}) ->
    livery_client:result().
call(Req, Next, Cfg) ->
    case livery_s3_credentials:current(Cfg#s3_config.credentials) of
        {ok, Creds} -> sign_request(Req, Next, Cfg, Creds);
        anonymous -> Next(Req);
        {error, Reason} -> {error, {credentials, Reason}}
    end.

-spec sign_request(
    livery_client:request(),
    livery_client:next(),
    #s3_config{},
    livery_s3_credentials:creds()
) -> livery_client:result().
sign_request(Req, Next, Cfg, Creds) ->
    #{method := M, url := Url, headers := Headers0, body := Body} = Req,
    {DateTime, Date} = now_timestamps(),
    PayloadHash = payload_hash(Body),
    %% A redirect layer may override the signing region per request via meta.
    Region = maps:get(region, maps:get(meta, Req, #{}), Cfg#s3_config.region),
    #{authority := Authority, path := Path, query := Query} = livery_s3_uri:url_parts(Url),
    Added0 = [
        {<<"host">>, Authority},
        {<<"x-amz-date">>, DateTime},
        {<<"x-amz-content-sha256">>, PayloadHash}
    ],
    Added =
        case maps:get(session_token, Creds, undefined) of
            undefined -> Added0;
            Tok -> [{<<"x-amz-security-token">>, Tok} | Added0]
        end,
    Headers1 = upsert_all(Headers0, Added),
    ToSign = [{N, V} || {N, V} <- Headers1, sign_header(N)],
    Auth = authorization(#{
        method => method_bin(M),
        path => Path,
        query => Query,
        headers => ToSign,
        payload_hash => PayloadHash,
        access_key_id => maps:get(access_key_id, Creds),
        secret => maps:get(secret_access_key, Creds),
        region => Region,
        service => ?S3_SERVICE,
        datetime => DateTime,
        date => Date
    }),
    Next(Req#{headers := upsert(Headers1, <<"authorization">>, Auth)}).

%%====================================================================
%% Pure signing primitive
%%====================================================================

-doc """
Compute the `Authorization` header value from explicit, already-canonical
inputs. `headers` is the exact set to sign; `path`/`query` are the canonical URI
and query string; `payload_hash` is the hex SHA-256 (or `UNSIGNED-PAYLOAD`).
""".
-spec authorization(sign_input()) -> binary().
authorization(#{access_key_id := AK} = P) ->
    {Sig, SignedHeaders, Scope} = sign(P),
    <<
        ?SIGV4_ALGORITHM/binary,
        " Credential=",
        AK/binary,
        "/",
        Scope/binary,
        ", SignedHeaders=",
        SignedHeaders/binary,
        ", Signature=",
        Sig/binary
    >>.

-spec sign(sign_input()) -> {binary(), binary(), binary()}.
sign(#{
    method := Method,
    path := Path,
    query := Query,
    headers := Headers,
    payload_hash := PayloadHash,
    secret := Secret,
    region := Region,
    service := Service,
    datetime := DateTime,
    date := Date
}) ->
    {CanonHeaders, SignedHeaders} = canonical_headers(Headers),
    CanonReq = <<
        Method/binary,
        "\n",
        Path/binary,
        "\n",
        Query/binary,
        "\n",
        CanonHeaders/binary,
        "\n",
        SignedHeaders/binary,
        "\n",
        PayloadHash/binary
    >>,
    Scope = <<Date/binary, "/", Region/binary, "/", Service/binary, "/aws4_request">>,
    StringToSign = <<
        ?SIGV4_ALGORITHM/binary,
        "\n",
        DateTime/binary,
        "\n",
        Scope/binary,
        "\n",
        (sha256_hex(CanonReq))/binary
    >>,
    Key = signing_key(Secret, Date, Region, Service),
    {hex_lower(hmac(Key, StringToSign)), SignedHeaders, Scope}.

%%====================================================================
%% Presigned URLs
%%====================================================================

-doc """
Build a presigned URL (query-string SigV4) with explicitly-resolved `Creds`.
`ExtraQuery` holds operation params (e.g. `versionId`); they are signed alongside
the `X-Amz-*` auth params. Only the `host` header is signed and the payload is
`UNSIGNED-PAYLOAD`.
""".
-spec presigned_url(
    #s3_config{},
    livery_s3_credentials:creds(),
    atom() | binary(),
    binary(),
    binary(),
    pos_integer(),
    [{binary(), binary()}],
    {binary(), binary()}
) -> binary().
presigned_url(Cfg, Creds, Method, Bucket, Key, Expires, ExtraQuery, {DateTime, Date}) ->
    {Url0, Authority} = livery_s3_uri:request_target(Cfg, Bucket, Key, []),
    #{path := Path} = livery_s3_uri:url_parts(Url0),
    Scope = <<
        Date/binary, "/", (Cfg#s3_config.region)/binary, "/", ?S3_SERVICE/binary, "/aws4_request"
    >>,
    Credential = <<(maps:get(access_key_id, Creds))/binary, "/", Scope/binary>>,
    AuthQuery0 = [
        {<<"X-Amz-Algorithm">>, ?SIGV4_ALGORITHM},
        {<<"X-Amz-Credential">>, Credential},
        {<<"X-Amz-Date">>, DateTime},
        {<<"X-Amz-Expires">>, integer_to_binary(Expires)},
        {<<"X-Amz-SignedHeaders">>, <<"host">>}
    ],
    AuthQuery =
        case maps:get(session_token, Creds, undefined) of
            undefined -> AuthQuery0;
            Tok -> [{<<"X-Amz-Security-Token">>, Tok} | AuthQuery0]
        end,
    CanonQuery = livery_s3_uri:canonical_query(ExtraQuery ++ AuthQuery),
    {Sig, _SignedHeaders, _Scope} = sign(#{
        method => method_bin(Method),
        path => Path,
        query => CanonQuery,
        headers => [{<<"host">>, Authority}],
        payload_hash => ?UNSIGNED_PAYLOAD,
        secret => maps:get(secret_access_key, Creds),
        region => Cfg#s3_config.region,
        service => ?S3_SERVICE,
        datetime => DateTime,
        date => Date
    }),
    <<
        (Cfg#s3_config.scheme)/binary,
        "://",
        Authority/binary,
        Path/binary,
        "?",
        CanonQuery/binary,
        "&X-Amz-Signature=",
        Sig/binary
    >>.

%%====================================================================
%% Presigned POST (browser form uploads)
%%====================================================================

-doc """
Signature of a base64 POST policy: the hex HMAC-SHA256 of the policy string with
the SigV4 signing key for `Date` (`yyyymmdd`) and `Region`.
""".
-spec post_signature(binary(), binary(), binary(), binary()) -> binary().
post_signature(Secret, Date, Region, PolicyB64) ->
    hex_lower(hmac(signing_key(Secret, Date, Region, ?S3_SERVICE), PolicyB64)).

-doc """
Build the URL and form fields of a presigned POST upload. The policy expires
`Expires` seconds after `DateTime` and holds one condition per signed field,
plus the restrictions in `Opts` (see `livery_s3:presign_post/5`).
""".
-spec presigned_post(
    #s3_config{},
    livery_s3_credentials:creds(),
    binary(),
    binary(),
    pos_integer(),
    map(),
    {binary(), binary()}
) -> #{url := binary(), fields := #{binary() => binary()}}.
presigned_post(Cfg, Creds, Bucket, Key, Expires, Opts, {DateTime, Date}) ->
    {Url, _Authority} = livery_s3_uri:request_target(Cfg, Bucket, undefined, []),
    Region = Cfg#s3_config.region,
    Scope = <<Date/binary, "/", Region/binary, "/", ?S3_SERVICE/binary, "/aws4_request">>,
    Auth0 = [
        {<<"x-amz-algorithm">>, ?SIGV4_ALGORITHM},
        {<<"x-amz-credential">>, <<(maps:get(access_key_id, Creds))/binary, "/", Scope/binary>>},
        {<<"x-amz-date">>, DateTime}
    ],
    Auth =
        case maps:get(session_token, Creds, undefined) of
            undefined -> Auth0;
            Tok -> Auth0 ++ [{<<"x-amz-security-token">>, Tok}]
        end,
    Extra = maps:to_list(maps:get(fields, Opts, #{})) ++ content_type_field(Opts),
    Signed = Extra ++ Auth,
    Conditions =
        [#{<<"bucket">> => Bucket}, key_condition(Key, Opts)] ++
            [#{N => V} || {N, V} <- Signed] ++
            post_restrictions(Opts),
    Policy = #{
        <<"expiration">> => expiration(DateTime, Expires),
        <<"conditions">> => Conditions
    },
    PolicyB64 = base64:encode(iolist_to_binary(json:encode(Policy))),
    Sig = post_signature(maps:get(secret_access_key, Creds), Date, Region, PolicyB64),
    Fields = maps:from_list(
        [{<<"key">>, Key}, {<<"policy">>, PolicyB64}, {<<"x-amz-signature">>, Sig} | Signed]
    ),
    #{url => Url, fields => Fields}.

%% A key holding `${filename}` is completed by the browser, so the policy can
%% only pin what comes before it. `key_starts_with` widens it explicitly.
-spec key_condition(binary(), map()) -> map() | [binary()].
key_condition(Key, Opts) ->
    case maps:get(key_starts_with, Opts, undefined) of
        undefined ->
            case binary:split(Key, <<"${filename}">>) of
                [Key] -> #{<<"key">> => Key};
                [Prefix, _] -> [<<"starts-with">>, <<"$key">>, Prefix]
            end;
        Prefix ->
            [<<"starts-with">>, <<"$key">>, Prefix]
    end.

-spec content_type_field(map()) -> [{binary(), binary()}].
content_type_field(Opts) ->
    case maps:get(content_type, Opts, undefined) of
        undefined -> [];
        CT -> [{<<"Content-Type">>, CT}]
    end.

-spec post_restrictions(map()) -> [term()].
post_restrictions(Opts) ->
    Range =
        case maps:get(content_length_range, Opts, undefined) of
            undefined -> [];
            {Min, Max} -> [[<<"content-length-range">>, Min, Max]]
        end,
    TypePrefix =
        case maps:get(content_type_starts_with, Opts, undefined) of
            undefined -> [];
            P -> [[<<"starts-with">>, <<"$Content-Type">>, P]]
        end,
    Range ++ TypePrefix ++ maps:get(conditions, Opts, []).

%% `20151229T000000Z` plus `Expires` seconds, as `2015-12-29T01:00:00.000Z`.
-spec expiration(binary(), pos_integer()) -> binary().
expiration(DateTime, Expires) ->
    <<Y:4/binary, Mo:2/binary, D:2/binary, "T", H:2/binary, Mi:2/binary, S:2/binary, "Z">> =
        DateTime,
    Start = calendar:datetime_to_gregorian_seconds(
        {
            {binary_to_integer(Y), binary_to_integer(Mo), binary_to_integer(D)},
            {binary_to_integer(H), binary_to_integer(Mi), binary_to_integer(S)}
        }
    ),
    format_datetime(
        "~4..0w-~2..0w-~2..0wT~2..0w:~2..0w:~2..0w.000Z",
        calendar:gregorian_seconds_to_datetime(Start + Expires)
    ).

%%====================================================================
%% Canonicalization helpers
%%====================================================================

-spec canonical_headers([{binary(), binary()}]) -> {binary(), binary()}.
canonical_headers(Headers) ->
    Normed = [{string:lowercase(N), trimall(V)} || {N, V} <- Headers],
    Names = lists:usort([N || {N, _} <- Normed]),
    Grouped = [{N, join([V || {N1, V} <- Normed, N1 =:= N], <<",">>)} || N <- Names],
    Canon = <<<<N/binary, ":", V/binary, "\n">> || {N, V} <- Grouped>>,
    Signed = join(Names, <<";">>),
    {Canon, Signed}.

%% Trim ends and collapse internal runs of spaces to a single space.
-spec trimall(binary()) -> binary().
trimall(V) ->
    collapse(string:trim(V), false, <<>>).

-spec collapse(binary(), boolean(), binary()) -> binary().
collapse(<<>>, _, Acc) -> Acc;
collapse(<<$\s, Rest/binary>>, true, Acc) -> collapse(Rest, true, Acc);
collapse(<<$\s, Rest/binary>>, false, Acc) -> collapse(Rest, true, <<Acc/binary, $\s>>);
collapse(<<C, Rest/binary>>, _, Acc) -> collapse(Rest, false, <<Acc/binary, C>>).

-spec sign_header(binary()) -> boolean().
sign_header(Name) ->
    L = string:lowercase(Name),
    L =:= <<"host">> orelse match_prefix(L, <<"x-amz-">>).

-spec match_prefix(binary(), binary()) -> boolean().
match_prefix(Bin, Prefix) ->
    PL = byte_size(Prefix),
    byte_size(Bin) >= PL andalso binary:part(Bin, 0, PL) =:= Prefix.

%%====================================================================
%% Crypto + small utilities
%%====================================================================

-spec signing_key(binary(), binary(), binary(), binary()) -> binary().
signing_key(Secret, Date, Region, Service) ->
    KDate = hmac(<<"AWS4", Secret/binary>>, Date),
    KRegion = hmac(KDate, Region),
    KService = hmac(KRegion, Service),
    hmac(KService, <<"aws4_request">>).

-spec hmac(binary(), binary()) -> binary().
hmac(Key, Data) -> crypto:mac(hmac, sha256, Key, Data).

-spec sha256_hex(iodata()) -> binary().
sha256_hex(Data) -> hex_lower(crypto:hash(sha256, Data)).

-spec hex_lower(binary()) -> binary().
hex_lower(Bin) ->
    <<<<(nibble(B bsr 4)), (nibble(B band 16#0F))>> || <<B>> <= Bin>>.

-spec nibble(0..15) -> byte().
nibble(N) when N < 10 -> $0 + N;
nibble(N) -> $a + (N - 10).

-spec payload_hash(empty | {full, iodata()} | {stream, term()}) -> binary().
payload_hash(empty) -> ?EMPTY_SHA256;
payload_hash({full, Data}) -> sha256_hex(Data);
payload_hash({stream, _}) -> ?UNSIGNED_PAYLOAD.

-spec method_bin(atom() | binary()) -> binary().
method_bin(M) when is_atom(M) -> string:uppercase(atom_to_binary(M, utf8));
method_bin(M) when is_binary(M) -> string:uppercase(M).

-doc "Return the current `{amz-datetime, yyyymmdd}` pair in UTC.".
-spec now_timestamps() -> {binary(), binary()}.
now_timestamps() ->
    DateTime = format_datetime("~4..0w~2..0w~2..0wT~2..0w~2..0w~2..0wZ", calendar:universal_time()),
    {DateTime, binary:part(DateTime, 0, 8)}.

-spec format_datetime(string(), calendar:datetime()) -> binary().
format_datetime(Format, {{Y, Mo, D}, {H, Mi, S}}) ->
    iolist_to_binary(io_lib:format(Format, [Y, Mo, D, H, Mi, S])).

-spec upsert_all([{binary(), binary()}], [{binary(), binary()}]) -> [{binary(), binary()}].
upsert_all(Headers, Adds) ->
    lists:foldl(fun({N, V}, Acc) -> upsert(Acc, N, V) end, Headers, Adds).

-spec upsert([{binary(), binary()}], binary(), binary()) -> [{binary(), binary()}].
upsert(Headers, Name, Value) ->
    L = string:lowercase(Name),
    [{Name, Value} | [KV || {K, _} = KV <- Headers, string:lowercase(K) =/= L]].

-spec join([binary()], binary()) -> binary().
join([], _Sep) -> <<>>;
join([H | T], Sep) -> lists:foldl(fun(P, Acc) -> <<Acc/binary, Sep/binary, P/binary>> end, H, T).
