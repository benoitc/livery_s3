%% SPDX-License-Identifier: Apache-2.0
%% Copyright 2026 Benoit Chesneau
-module(livery_s3).
-moduledoc """
An S3-compatible object storage client built on the livery client.

Build a client once with `new/1` (endpoint, region, credentials, addressing
style), then call the operations: object CRUD with metadata and byte ranges,
integrity checksums, server-side encryption, object tagging, bucket management,
versioning, multipart upload, copy, batch delete, presigned URLs, and presigned
POST uploads. `credentials => anonymous` reads public buckets unsigned. Works
against AWS S3 and S3-compatible stores (Garage, MinIO, Ceph, …); use
`addressing => path` (the default) for the widest compatibility.

```erlang
C = livery_s3:new(#{
    endpoint => <<"http://127.0.0.1:3900">>,
    region   => <<"garage">>,
    access_key_id     => <<"GK...">>,
    secret_access_key => <<"...">>
}),
ok = livery_s3:create_bucket(C, <<"photos">>),
{ok, _} = livery_s3:put_object(C, <<"photos">>, <<"cat.jpg">>, Bytes,
                               #{content_type => <<"image/jpeg">>,
                                 metadata => #{<<"album">> => <<"holiday">>}}),
{ok, #{body := Bytes}} = livery_s3:get_object(C, <<"photos">>, <<"cat.jpg">>).
```

Transport, retries, and timeouts come from the underlying `livery_client`
layer stack; request signing is AWS Signature V4 (`livery_s3_sigv4`). All
operations return `{ok, _}`/`ok` or `{error, Reason}`; S3 error bodies surface
as `{error, {s3, Code, Message, #{status => S, request_id => RId}}}`.
""".

-include("livery_s3.hrl").

%% Construction.
-export([new/1, presign/5, presign/6, presign_post/5]).
%% Objects.
-export([put_object/4, put_object/5]).
-export([get_object/3, get_object/4]).
-export([head_object/3, head_object/4]).
-export([delete_object/3, delete_object/4]).
-export([copy_object/5, copy_object/6]).
%% Object tagging.
-export([put_object_tagging/4, put_object_tagging/5]).
-export([get_object_tagging/3, get_object_tagging/4]).
-export([delete_object_tagging/3, delete_object_tagging/4]).
%% Buckets.
-export([list_buckets/1]).
-export([create_bucket/2, create_bucket/3]).
-export([delete_bucket/2, head_bucket/2, get_bucket_location/2]).
-export([list_objects/2, list_objects/3, list_objects_all/2, list_objects_all/3]).
%% Versioning.
-export([
    get_bucket_versioning/2,
    put_bucket_versioning/3,
    list_object_versions/2,
    list_object_versions/3
]).
%% Multipart.
-export([create_multipart_upload/3, create_multipart_upload/4]).
-export([upload_part/6, upload_part/7, abort_multipart_upload/4]).
-export([complete_multipart_upload/5, complete_multipart_upload/6]).
-export([upload_part_copy/7, upload_part_copy/8]).
-export([list_parts/4, list_parts/5, list_multipart_uploads/2, list_multipart_uploads/3]).
%% Batch delete.
-export([delete_objects/3]).

-export_type([client/0, reason/0, part/0]).

-record(s3_client, {
    config :: #s3_config{},
    http :: livery_client:client(),
    timeout :: timeout(),
    %% Sent (and signed) on every request: requester-pays, expected owner.
    headers = [] :: [{binary(), binary()}]
}).

-opaque client() :: #s3_client{}.
-type reason() ::
    not_found
    | not_modified
    | precondition_failed
    | conditional_request_conflict
    | overloaded
    | circuit_open
    | timeout
    | {s3, binary(), binary(), map()}
    | term().
-type bucket() :: binary().
-type key() :: binary().
-type tags() :: #{binary() => binary()}.
-type body() :: iodata() | {full, iodata()} | {stream, fun(() -> eof | {ok, binary(), fun()})}.
%% A completed part: number and ETag, plus the checksums of the part when the
%% upload was created with a checksum algorithm.
-type part() ::
    {pos_integer(), binary()}
    | {pos_integer(), binary(), #{livery_s3_checksum:algorithm() => binary()}}.

%% S3-tuned retry defaults: transient server statuses + throttling, idempotent
%% ops only (livery_client_retry never replays streamed bodies or POST).
-define(DEFAULT_RETRY, #{max => 3, backoff => {200, 2.0}, statuses => [429, 500, 502, 503, 504]}).

%%====================================================================
%% Construction
%%====================================================================

-doc """
Build a client. Options:

* `endpoint` (required) - base URL, e.g. `<<"https://s3.eu-west-1.amazonaws.com">>`
  or `<<"http://127.0.0.1:3900">>`.
* Credentials (one required): `access_key_id` + `secret_access_key`
  (+ optional `session_token`) for static keys, or `credentials => Provider`
  to source them from the environment, the shared config file, EC2/ECS instance
  metadata, web-identity/STS, or the `default` chain. See `livery_s3_credentials`.
  Refreshing providers (`imds`, `{web_identity, _}`) need the `livery_s3`
  application started. `credentials => anonymous` sends every request
  unsigned, for public buckets; `presign/6` and `presign_post/5` then return
  `{error, {credentials, anonymous}}`.
* `region` - default `<<"us-east-1">>`.
* `addressing` - `path` (default) or `virtual` (`bucket.host`).
* `timeout` - per-request timeout in ms (default 30000), passed to the
  adapter with each request. The default hackney adapter applies it as
  `recv_timeout`; a custom `adapter` decides what to do with it.
* `request_payer => requester` - accept the request charges of a Requester
  Pays bucket (`x-amz-request-payer`); also added to presigned URLs.
* `expected_bucket_owner => AccountId` - make AWS reject a request when the
  bucket belongs to another account (`x-amz-expected-bucket-owner`).

Both are AWS features; other stores ignore the headers.

Resilience (built on `livery_client` layers, outermost to innermost
`[concurrency, circuit_breaker, redirect, retry, balance, signing]`; only
redirect, retry and signing are on by default):

* `retry` - `true` (default), `false`, or an options map merged over the S3
  defaults `#{max => 3, backoff => {200, 2.0}, statuses => [429,500,502,503,504]}`.
  Retries idempotent ops on transient statuses and connection errors, honoring a
  `Retry-After` header when present; streamed request bodies and non-idempotent
  methods are never replayed.
* `follow_region_redirects` - `true` (default) follows S3 region redirects
  (`301 PermanentRedirect` / `400 AuthorizationHeaderMalformed`) by re-signing
  for the corrected region/host and retrying once; `false` disables it.
* `circuit_breaker` - `true`, `false` (default), or an options map (`name`
  defaults to the endpoint authority). Trips on connection-level failures.
* `concurrency` - a positive integer cap on in-flight requests, or `false`
  (default); over the cap returns `{error, overloaded}`.
* `endpoints` - a list of base URLs to spread/fail over (path-style only, same
  region and credentials), or pass `balance => Map` for full control.

`circuit_breaker` and `endpoints`/`balance` are ETS-backed and require the
`livery` application to be started. `retry` and `concurrency` need nothing.

* `stack` - a full `livery_client` layer stack that replaces every layer above,
  region redirects included: add `{livery_s3_redirect, #{max => 1}}` to your
  stack to keep following them. Signing is still appended innermost. The
  spawn-based `livery_client:timeout/1` layer is incompatible with streamed
  downloads, so it is never added by default.
* `adapter`, `adapter_opts` - forwarded to `livery_client:new/1`. The default
  adapter is livery's `livery_client_hackney`; tune hackney (pools, TLS) with
  `adapter_opts => #{hackney => HackneyOpts}`.
""".
-spec new(map()) -> client().
new(Opts) ->
    Endpoint = maps:get(endpoint, Opts),
    #{scheme := Scheme, host := Host, port := Port} = livery_s3_uri:parse_endpoint(Endpoint),
    Cfg = #s3_config{
        scheme = Scheme,
        host = Host,
        port = Port,
        region = maps:get(region, Opts, <<"us-east-1">>),
        credentials = build_credentials(Opts),
        addressing = maps:get(addressing, Opts, path)
    },
    Http = livery_client:new(#{
        base_url => <<>>,
        adapter => maps:get(adapter, Opts, livery_client_hackney),
        adapter_opts => maps:get(adapter_opts, Opts, #{}),
        stack => build_stack(Cfg, Opts)
    }),
    #s3_client{
        config = Cfg,
        http = Http,
        timeout = maps:get(timeout, Opts, 30000),
        headers = account_headers(Opts)
    }.

-spec account_headers(map()) -> [{binary(), binary()}].
account_headers(Opts) ->
    Payer =
        case maps:get(request_payer, Opts, undefined) of
            undefined -> [];
            requester -> [{<<"x-amz-request-payer">>, <<"requester">>}]
        end,
    Payer ++
        livery_s3_request:opt_pair(
            <<"x-amz-expected-bucket-owner">>, expected_bucket_owner, Opts
        ).

%% Static `access_key_id`/`secret_access_key` are shorthand for a {static, ...}
%% provider; otherwise `credentials` names a provider. One is required.
-spec build_credentials(map()) -> livery_s3_credentials:handle().
build_credentials(Opts) ->
    Provider =
        case maps:is_key(access_key_id, Opts) of
            true ->
                {static, maps:get(access_key_id, Opts), maps:get(secret_access_key, Opts),
                    maps:get(session_token, Opts, undefined)};
            false ->
                maps:get(credentials, Opts, undefined)
        end,
    case Provider of
        undefined ->
            error(missing_credentials);
        _ ->
            case livery_s3_credentials:prepare(Provider) of
                {ok, Handle} -> Handle;
                {error, Reason} -> error({credentials, Reason})
            end
    end.

%% Compose the layer stack outermost-first; signing is always innermost. A
%% user-supplied `stack` bypasses the resilience builders.
-spec build_stack(#s3_config{}, map()) -> livery_client:stack().
build_stack(Cfg, Opts) ->
    Layers =
        case maps:find(stack, Opts) of
            {ok, Custom} ->
                Custom;
            error ->
                lists:append([
                    concurrency_layer(Opts),
                    circuit_layer(Cfg, Opts),
                    redirect_layer(Opts),
                    retry_layer(Opts),
                    balance_layer(Opts)
                ])
        end,
    Layers ++ [{livery_s3_sigv4, Cfg}].

-spec redirect_layer(map()) -> livery_client:stack().
redirect_layer(Opts) ->
    case maps:get(follow_region_redirects, Opts, true) of
        false -> [];
        true -> [{livery_s3_redirect, #{max => 1}}]
    end.

-spec retry_layer(map()) -> livery_client:stack().
retry_layer(Opts) ->
    case maps:get(retry, Opts, true) of
        false -> [];
        true -> [livery_client:retry(?DEFAULT_RETRY)];
        Map when is_map(Map) -> [livery_client:retry(maps:merge(?DEFAULT_RETRY, Map))]
    end.

-spec circuit_layer(#s3_config{}, map()) -> livery_client:stack().
circuit_layer(Cfg, Opts) ->
    case maps:get(circuit_breaker, Opts, false) of
        false -> [];
        true -> [livery_client:circuit_breaker(circuit_opts(Cfg, #{}))];
        Map when is_map(Map) -> [livery_client:circuit_breaker(circuit_opts(Cfg, Map))]
    end.

-spec circuit_opts(#s3_config{}, map()) -> map().
circuit_opts(Cfg, Map) ->
    {_Url, Authority} = livery_s3_uri:request_target(Cfg, undefined, undefined, []),
    maps:merge(#{name => Authority, window => 20, trip => 0.5, cooldown => 5000}, Map).

-spec concurrency_layer(map()) -> livery_client:stack().
concurrency_layer(Opts) ->
    case maps:get(concurrency, Opts, false) of
        false -> [];
        N when is_integer(N), N > 0 -> [livery_client:concurrency(N)]
    end.

-spec balance_layer(map()) -> livery_client:stack().
balance_layer(Opts) ->
    case {maps:get(endpoints, Opts, undefined), maps:get(balance, Opts, undefined)} of
        {undefined, undefined} ->
            [];
        {_, Map} when is_map(Map) ->
            [livery_client:balance(Map)];
        {Endpoints, undefined} when is_list(Endpoints) ->
            [
                livery_client:balance(#{
                    name => {livery_s3_balance, Endpoints},
                    endpoints => Endpoints,
                    policy => p2c
                })
            ]
    end.

-doc "Generate a presigned URL valid for `Expires` seconds. See `presign/6`.".
-spec presign(client(), atom() | binary(), bucket(), key(), pos_integer()) ->
    {ok, binary()} | {error, reason()}.
presign(Client, Method, Bucket, Key, Expires) ->
    presign(Client, Method, Bucket, Key, Expires, #{}).

-doc """
Generate a presigned URL. `Opts` may carry `version_id` and the
`response_content_*` overrides (e.g. force a download filename). The URL signs
only the `host` header with an `UNSIGNED-PAYLOAD`, so it can be used directly by
a browser or any HTTP client.
""".
-spec presign(client(), atom() | binary(), bucket(), key(), pos_integer(), map()) ->
    {ok, binary()} | {error, reason()}.
presign(#s3_client{config = Cfg, headers = Account}, Method, Bucket, Key, Expires, Opts) ->
    case livery_s3_credentials:current(Cfg#s3_config.credentials) of
        {ok, Creds} ->
            Now = livery_s3_sigv4:now_timestamps(),
            Payer = [P || {<<"x-amz-request-payer">>, _} = P <- Account],
            Extra =
                livery_s3_request:version_query(Opts) ++ livery_s3_request:response_query(Opts) ++
                    Payer,
            {ok,
                livery_s3_sigv4:presigned_url(
                    Cfg, Creds, Method, Bucket, Key, Expires, Extra, Now
                )};
        anonymous ->
            {error, {credentials, anonymous}};
        {error, Reason} ->
            {error, {credentials, Reason}}
    end.

-doc """
Presign a browser form upload (HTTP POST) of `Key` into `Bucket`, valid for
`Expires` seconds. Returns `{ok, #{url => Url, fields => Fields}}`: render a
`multipart/form-data` form that POSTs to `Url` with every entry of `Fields` as a
form field, followed by the `file` field. The signed policy limits the upload:

* `Key` may end in `${filename}`, completed by the browser from the chosen
  file; the policy then pins only the part before it. `key_starts_with =>
  Prefix` allows any key under `Prefix`.
* `content_length_range => {Min, Max}` - accepted file size in bytes.
* `content_type => CT` - adds a `Content-Type` field the upload must keep;
  `content_type_starts_with => <<"image/">>` allows a family instead.
* `fields => #{Name => Value}` - extra fields signed as exact matches, e.g.
  `<<"acl">>`, `<<"success_action_status">>`, `<<"x-amz-meta-...">>`.
* `conditions => [Condition]` - raw policy conditions, for anything else.
""".
-spec presign_post(client(), bucket(), key(), pos_integer(), map()) ->
    {ok, #{url := binary(), fields := #{binary() => binary()}}} | {error, reason()}.
presign_post(#s3_client{config = Cfg}, Bucket, Key, Expires, Opts) ->
    case livery_s3_credentials:current(Cfg#s3_config.credentials) of
        {ok, Creds} ->
            Now = livery_s3_sigv4:now_timestamps(),
            {ok, livery_s3_sigv4:presigned_post(Cfg, Creds, Bucket, Key, Expires, Opts, Now)};
        anonymous ->
            {error, {credentials, anonymous}};
        {error, Reason} ->
            {error, {credentials, Reason}}
    end.

%%====================================================================
%% Objects
%%====================================================================

-doc """
Upload an object. `Body` is `iodata()` or a `{stream, Producer}` body; a stream
needs `content_length` (see `put_object/5`).
""".
-spec put_object(client(), bucket(), key(), body()) -> {ok, map()} | {error, reason()}.
put_object(Client, Bucket, Key, Body) ->
    put_object(Client, Bucket, Key, Body, #{}).

-doc """
Upload an object with options: `content_type`, `cache_control`,
`content_disposition`, `content_encoding`, `storage_class`, `acl`,
`metadata` (`#{Name => Value}` mapped to `x-amz-meta-*`), and `tagging`
(`#{Key => Value}` object tags).

Conditional writes (backend-dependent): `if_none_match => <<"*">>` puts only if
the object does not exist, `if_match => ETag` only if it matches; a failed
precondition yields `{error, precondition_failed}`. `content_md5 => true` adds a
base64 `Content-MD5` integrity header (full-body uploads only).

A `{stream, Producer}` body needs `content_length => Bytes`, sent as
`Content-Length`: AWS and RustFS refuse an upload without it, so a stream
without it returns `{error, content_length_required}` before anything is sent.
For data of unknown size, use a multipart upload. A `Producer` that yields more
or fewer bytes than declared fails the request.

Integrity checksums: `checksum => crc32 | crc32c | sha1 | sha256` computes the
value over a full body and sends it as `x-amz-checksum-<alg>`; the store
rejects the upload when it does not match. `checksum => {Alg, Base64}` sends a
value you computed, the only form a `{stream, _}` body accepts. The result
carries `checksum => #{Alg => Base64}` when the store echoes it.

Server-side encryption (see `livery_s3_sse`): `sse => aes256` (SSE-S3),
`sse => {kms, KeyId | undefined}` with optional `sse_kms_context` and
`bucket_key_enabled` (SSE-KMS), or `sse_customer_key => <<_:256>>` (SSE-C). An
SSE-C object needs the same key on every later read. The result carries `sse`,
`sse_kms_key_id`, `sse_customer_algorithm` when the store reports them.
""".
-spec put_object(client(), bucket(), key(), body(), map()) -> {ok, map()} | {error, reason()}.
put_object(Client, Bucket, Key, Body, Opts) ->
    Body1 = livery_s3_request:to_body(Body),
    maybe
        {ok, Length} ?= livery_s3_request:length_header(Opts, Body1),
        {ok, Sums} ?= livery_s3_checksum:headers(Opts, Body1),
        {ok, Sse} ?= livery_s3_sse:write_headers(Opts),
        Headers =
            livery_s3_request:object_write_headers(Opts) ++
                livery_s3_request:conditional_headers(Opts) ++
                livery_s3_request:md5_headers(Opts, Body1) ++ Sums ++ Sse ++ Length,
        {ok, Resp} ?= request(Client, put, Bucket, Key, [], Headers, Body1, #{}),
        case livery_client:status(Resp) of
            S when S >= 200, S < 300 -> {ok, livery_s3_response:write_result(Resp)};
            412 -> {error, precondition_failed};
            _ -> livery_s3_response:decode_error(Resp)
        end
    end.

-doc "Download an object. See `get_object/4`.".
-spec get_object(client(), bucket(), key()) -> {ok, map()} | {error, reason()}.
get_object(Client, Bucket, Key) ->
    get_object(Client, Bucket, Key, #{}).

-doc """
Download an object. `Opts`:

* `range` - `{Start, End}`, `{Start, eof}`, or `{suffix, N}` (last N bytes).
* `version_id` - read a specific version.
* `stream` - when `true`, the result's `body` is a `{stream, Reader}` to drain
  with `livery_client:read/2`; otherwise it is the full binary.
* conditional headers `if_match`, `if_none_match`, `if_modified_since`,
  `if_unmodified_since`; a `304` yields `{error, not_modified}` and a `412`
  yields `{error, precondition_failed}`.
* response-header overrides `response_content_type`, `response_content_disposition`,
  `response_cache_control`, `response_content_encoding`, `response_content_language`,
  `response_expires`.
* `checksum_mode => true` - ask the store to return the object's checksum.
* `sse_customer_key` - the SSE-C key the object was written with.

The result map carries `body`, `metadata`, and (when present) `content_type`,
`content_length`, `etag`, `last_modified`, `version_id`, `checksum`, and the
encryption fields.
""".
-spec get_object(client(), bucket(), key(), map()) -> {ok, map()} | {error, reason()}.
get_object(Client, Bucket, Key, Opts) ->
    Stream = maps:get(stream, Opts, false),
    Query = livery_s3_request:version_query(Opts) ++ livery_s3_request:response_query(Opts),
    maybe
        {ok, Sse} ?= livery_s3_sse:customer_headers(Opts),
        Headers =
            livery_s3_request:range_headers(Opts) ++ livery_s3_request:conditional_headers(Opts) ++
                livery_s3_request:checksum_mode_header(Opts) ++ Sse,
        {ok, Resp} ?= request(Client, get, Bucket, Key, Query, Headers, empty, #{stream => Stream}),
        case livery_client:status(Resp) of
            S when S =:= 200; S =:= 206 -> {ok, livery_s3_response:read_result(Resp, Stream)};
            304 -> {error, not_modified};
            412 -> {error, precondition_failed};
            _ -> livery_s3_response:decode_error(Resp)
        end
    end.

-doc "Fetch object metadata without the body. Missing object yields `not_found`.".
-spec head_object(client(), bucket(), key()) -> {ok, map()} | {error, reason()}.
head_object(Client, Bucket, Key) ->
    head_object(Client, Bucket, Key, #{}).

-doc """
Fetch object metadata. `Opts` may carry `version_id`, `checksum_mode`,
`sse_customer_key`, and the same conditional headers as `get_object/4` (`304`
-> `not_modified`, `412` -> `precondition_failed`).
""".
-spec head_object(client(), bucket(), key(), map()) -> {ok, map()} | {error, reason()}.
head_object(Client, Bucket, Key, Opts) ->
    Query = livery_s3_request:version_query(Opts),
    maybe
        {ok, Sse} ?= livery_s3_sse:customer_headers(Opts),
        Headers =
            livery_s3_request:conditional_headers(Opts) ++
                livery_s3_request:checksum_mode_header(Opts) ++ Sse,
        {ok, Resp} ?= request(Client, head, Bucket, Key, Query, Headers, empty, #{}),
        case livery_client:status(Resp) of
            200 -> {ok, livery_s3_response:object_meta(Resp)};
            304 -> {error, not_modified};
            412 -> {error, precondition_failed};
            404 -> {error, not_found};
            _ -> livery_s3_response:decode_error(Resp)
        end
    end.

-doc "Delete an object. `Opts` may carry `version_id` to delete a version.".
-spec delete_object(client(), bucket(), key()) -> ok | {error, reason()}.
delete_object(Client, Bucket, Key) ->
    delete_object(Client, Bucket, Key, #{}).

-spec delete_object(client(), bucket(), key(), map()) -> ok | {error, reason()}.
delete_object(Client, Bucket, Key, Opts) ->
    Query = livery_s3_request:version_query(Opts),
    expect_ok(request(Client, delete, Bucket, Key, Query, [], empty, #{})).

-doc "Server-side copy. See `copy_object/6`.".
-spec copy_object(client(), bucket(), key(), bucket(), key()) -> {ok, map()} | {error, reason()}.
copy_object(Client, SrcBucket, SrcKey, DstBucket, DstKey) ->
    copy_object(Client, SrcBucket, SrcKey, DstBucket, DstKey, #{}).

-doc """
Server-side copy of `SrcBucket/SrcKey` to `DstBucket/DstKey`. `Opts` accepts the
same write options as `put_object/5`, including encryption of the copy;
supplying `metadata` switches the metadata directive to `REPLACE`, and
supplying `tagging` switches the tagging directive to `REPLACE` (otherwise the
copy keeps the source's tags). An SSE-C source needs
`copy_source_sse_customer_key`.
""".
-spec copy_object(client(), bucket(), key(), bucket(), key(), map()) ->
    {ok, map()} | {error, reason()}.
copy_object(Client, SrcBucket, SrcKey, DstBucket, DstKey, Opts) ->
    maybe
        {ok, Sse} ?= livery_s3_sse:write_headers(Opts),
        {ok, SrcSse} ?= livery_s3_sse:copy_source_headers(Opts),
        Headers0 = [
            {<<"x-amz-copy-source">>, livery_s3_request:copy_source(SrcBucket, SrcKey, Opts)}
            | livery_s3_request:object_write_headers(Opts) ++ Sse ++ SrcSse
        ],
        Headers =
            livery_s3_request:copy_directive_headers(Opts) ++ Headers0,
        {ok, Resp} ?= request(Client, put, DstBucket, DstKey, [], Headers, empty, #{}),
        on_result_xml(Resp, <<"CopyObjectResult">>, fun livery_s3_response:copy_result/2)
    end.

%%====================================================================
%% Object tagging
%%====================================================================

-doc "Replace an object's tag set. See `put_object_tagging/5`.".
-spec put_object_tagging(client(), bucket(), key(), tags()) -> ok | {error, reason()}.
put_object_tagging(Client, Bucket, Key, Tags) ->
    put_object_tagging(Client, Bucket, Key, Tags, #{}).

-doc """
Replace the tag set of an object (or of `version_id`) with `Tags`, a map of tag
key to value. S3 allows up to 10 tags per object. Tags can also be set at write
time with the `tagging` option of `put_object/5`.
""".
-spec put_object_tagging(client(), bucket(), key(), tags(), map()) -> ok | {error, reason()}.
put_object_tagging(Client, Bucket, Key, Tags, Opts) ->
    Body = livery_s3_request:build_tagging_xml(Tags),
    Query = [{<<"tagging">>, <<>>} | livery_s3_request:version_query(Opts)],
    Headers = [{<<"content-md5">>, base64:encode(crypto:hash(md5, Body))}],
    expect_ok(request(Client, put, Bucket, Key, Query, Headers, {full, Body}, #{})).

-doc "Read an object's tags. See `get_object_tagging/4`.".
-spec get_object_tagging(client(), bucket(), key()) -> {ok, tags()} | {error, reason()}.
get_object_tagging(Client, Bucket, Key) ->
    get_object_tagging(Client, Bucket, Key, #{}).

-doc "Read the tags of an object (or of `version_id`) as `#{Key => Value}`.".
-spec get_object_tagging(client(), bucket(), key(), map()) -> {ok, tags()} | {error, reason()}.
get_object_tagging(Client, Bucket, Key, Opts) ->
    Query = [{<<"tagging">>, <<>>} | livery_s3_request:version_query(Opts)],
    case request(Client, get, Bucket, Key, Query, [], empty, #{}) of
        {ok, Resp} -> on_2xx(Resp, fun(R) -> {ok, livery_s3_response:parse_tagging(R)} end);
        {error, _} = E -> E
    end.

-doc "Remove every tag from an object. See `delete_object_tagging/4`.".
-spec delete_object_tagging(client(), bucket(), key()) -> ok | {error, reason()}.
delete_object_tagging(Client, Bucket, Key) ->
    delete_object_tagging(Client, Bucket, Key, #{}).

-doc "Remove every tag from an object (or from `version_id`).".
-spec delete_object_tagging(client(), bucket(), key(), map()) -> ok | {error, reason()}.
delete_object_tagging(Client, Bucket, Key, Opts) ->
    Query = [{<<"tagging">>, <<>>} | livery_s3_request:version_query(Opts)],
    expect_ok(request(Client, delete, Bucket, Key, Query, [], empty, #{})).

%%====================================================================
%% Buckets
%%====================================================================

-doc "List all buckets owned by the caller.".
-spec list_buckets(client()) -> {ok, [map()]} | {error, reason()}.
list_buckets(Client) ->
    case request(Client, get, undefined, undefined, [], [], empty, #{}) of
        {ok, Resp} -> on_2xx(Resp, fun livery_s3_response:parse_list_buckets/1);
        {error, _} = E -> E
    end.

-doc "Create a bucket. See `create_bucket/3`.".
-spec create_bucket(client(), bucket()) -> ok | {error, reason()}.
create_bucket(Client, Bucket) ->
    create_bucket(Client, Bucket, #{}).

-doc """
Create a bucket. `Opts`: `acl` and, for AWS regions other than `us-east-1`,
`location_constraint => Region` (sent as a `CreateBucketConfiguration`). Most
S3-compatible stores need no body.
""".
-spec create_bucket(client(), bucket(), map()) -> ok | {error, reason()}.
create_bucket(Client, Bucket, Opts) ->
    Body = livery_s3_request:create_bucket_body(Opts),
    Headers = livery_s3_request:opt_pair(<<"x-amz-acl">>, acl, Opts),
    expect_ok(
        request(Client, put, Bucket, undefined, [], Headers, livery_s3_request:to_body(Body), #{})
    ).

-doc "Delete an (empty) bucket.".
-spec delete_bucket(client(), bucket()) -> ok | {error, reason()}.
delete_bucket(Client, Bucket) ->
    expect_ok(request(Client, delete, Bucket, undefined, [], [], empty, #{})).

-doc "Check a bucket exists and is accessible. Missing bucket yields `not_found`.".
-spec head_bucket(client(), bucket()) -> ok | {error, reason()}.
head_bucket(Client, Bucket) ->
    case request(Client, head, Bucket, undefined, [], [], empty, #{}) of
        {ok, Resp} ->
            case livery_client:status(Resp) of
                S when S >= 200, S < 300 -> ok;
                404 -> {error, not_found};
                _ -> livery_s3_response:decode_error(Resp)
            end;
        {error, _} = E ->
            E
    end.

-doc "Return the bucket's region. An empty `LocationConstraint` maps to `us-east-1`.".
-spec get_bucket_location(client(), bucket()) -> {ok, binary()} | {error, reason()}.
get_bucket_location(Client, Bucket) ->
    case request(Client, get, Bucket, undefined, [{<<"location">>, <<>>}], [], empty, #{}) of
        {ok, Resp} ->
            on_2xx(Resp, fun(R) -> {ok, livery_s3_response:bucket_location(R)} end);
        {error, _} = E ->
            E
    end.

-doc "List objects (ListObjectsV2), one page. See `list_objects/3`.".
-spec list_objects(client(), bucket()) -> {ok, map()} | {error, reason()}.
list_objects(Client, Bucket) ->
    list_objects(Client, Bucket, #{}).

-doc """
List objects (ListObjectsV2). `Opts`: `prefix`, `delimiter`, `max_keys`,
`continuation_token`, `start_after`, `encoding_type`. Result: `objects`,
`common_prefixes`, `is_truncated`, `next_continuation_token`.

`encoding_type => url` has the store URL-encode the keys in its response and
decodes them here. Use it when keys may hold characters XML cannot carry, such
as control characters; the result holds the original keys either way.
""".
-spec list_objects(client(), bucket(), map()) -> {ok, map()} | {error, reason()}.
list_objects(Client, Bucket, Opts) ->
    Query = [{<<"list-type">>, <<"2">>} | livery_s3_request:list_query(Opts)],
    case request(Client, get, Bucket, undefined, Query, [], empty, #{}) of
        {ok, Resp} ->
            on_2xx(Resp, fun(R) ->
                {ok,
                    livery_s3_response:decode_listing(
                        livery_s3_response:parse_list_objects(R), Opts
                    )}
            end);
        {error, _} = E ->
            E
    end.

-doc "List every object, following continuation tokens. See `list_objects/3`.".
-spec list_objects_all(client(), bucket()) -> {ok, map()} | {error, reason()}.
list_objects_all(Client, Bucket) ->
    list_objects_all(Client, Bucket, #{}).

-spec list_objects_all(client(), bucket(), map()) -> {ok, map()} | {error, reason()}.
list_objects_all(Client, Bucket, Opts) ->
    list_all_loop(Client, Bucket, Opts, [], []).

-spec list_all_loop(client(), bucket(), map(), [map()], [binary()]) ->
    {ok, map()} | {error, reason()}.
list_all_loop(Client, Bucket, Opts, AccObjects, AccPrefixes) ->
    case list_objects(Client, Bucket, Opts) of
        {ok, #{
            objects := O,
            common_prefixes := P,
            is_truncated := true,
            next_continuation_token := Tok
        }} when Tok =/= undefined ->
            list_all_loop(
                Client, Bucket, Opts#{continuation_token => Tok}, AccObjects ++ O, AccPrefixes ++ P
            );
        {ok, #{objects := O, common_prefixes := P}} ->
            {ok, #{objects => AccObjects ++ O, common_prefixes => AccPrefixes ++ P}};
        {error, _} = E ->
            E
    end.

%%====================================================================
%% Versioning
%%====================================================================

-doc "Read a bucket's versioning state: `enabled`, `suspended`, or `none`.".
-spec get_bucket_versioning(client(), bucket()) ->
    {ok, enabled | suspended | none} | {error, reason()}.
get_bucket_versioning(Client, Bucket) ->
    case request(Client, get, Bucket, undefined, [{<<"versioning">>, <<>>}], [], empty, #{}) of
        {ok, Resp} ->
            on_2xx(Resp, fun(R) -> {ok, livery_s3_response:versioning(R)} end);
        {error, _} = E ->
            E
    end.

-doc "Enable or suspend versioning on a bucket.".
-spec put_bucket_versioning(client(), bucket(), enabled | suspended) -> ok | {error, reason()}.
put_bucket_versioning(Client, Bucket, State) ->
    Body = livery_s3_request:versioning_xml(State),
    Query = [{<<"versioning">>, <<>>}],
    expect_ok(request(Client, put, Bucket, undefined, Query, [], {full, Body}, #{})).

-doc "List object versions. See `list_object_versions/3`.".
-spec list_object_versions(client(), bucket()) -> {ok, map()} | {error, reason()}.
list_object_versions(Client, Bucket) ->
    list_object_versions(Client, Bucket, #{}).

-doc """
List object versions and delete markers. `Opts`: `prefix`, `delimiter`,
`max_keys`, `key_marker`, `version_id_marker`, `encoding_type` (as in
`list_objects/3`). Result: `versions`, `delete_markers`, `is_truncated`,
`next_key_marker`, `next_version_id_marker`.
""".
-spec list_object_versions(client(), bucket(), map()) -> {ok, map()} | {error, reason()}.
list_object_versions(Client, Bucket, Opts) ->
    Query = [{<<"versions">>, <<>>} | livery_s3_request:versions_query(Opts)],
    case request(Client, get, Bucket, undefined, Query, [], empty, #{}) of
        {ok, Resp} ->
            on_2xx(Resp, fun(R) ->
                {ok, livery_s3_response:decode_listing(livery_s3_response:parse_versions(R), Opts)}
            end);
        {error, _} = E ->
            E
    end.

%%====================================================================
%% Multipart
%%====================================================================

-doc "Begin a multipart upload, returning an upload id. See `create_multipart_upload/4`.".
-spec create_multipart_upload(client(), bucket(), key()) -> {ok, binary()} | {error, reason()}.
create_multipart_upload(Client, Bucket, Key) ->
    create_multipart_upload(Client, Bucket, Key, #{}).

-doc """
Begin a multipart upload. `Opts` accepts the `put_object/5` write options, plus
`checksum_algorithm => crc32 | crc32c | sha1 | sha256` to have every part
checksummed. With it, pass `checksum => Alg` to `upload_part/7` and the
returned checksums to `complete_multipart_upload/5` as `{N, ETag, Checksums}`.

Encryption options (`sse`, `sse_customer_key`, ...) are chosen here. With
SSE-C, pass the same `sse_customer_key` to every `upload_part/7` and
`upload_part_copy/8`.
""".
-spec create_multipart_upload(client(), bucket(), key(), map()) ->
    {ok, binary()} | {error, reason()}.
create_multipart_upload(Client, Bucket, Key, Opts) ->
    maybe
        {ok, Sse} ?= livery_s3_sse:write_headers(Opts),
        Headers =
            livery_s3_request:object_write_headers(Opts) ++
                livery_s3_checksum:algorithm_header(Opts) ++ Sse,
        Query = [{<<"uploads">>, <<>>}],
        {ok, Resp} ?= request(Client, post, Bucket, Key, Query, Headers, empty, #{}),
        on_2xx(Resp, fun(R) -> {ok, livery_s3_response:upload_id(R)} end)
    end.

-doc "Upload one part (1-based `PartNumber`). See `upload_part/7`.".
-spec upload_part(client(), bucket(), key(), binary(), pos_integer(), body()) ->
    {ok, map()} | {error, reason()}.
upload_part(Client, Bucket, Key, UploadId, PartNumber, Body) ->
    upload_part(Client, Bucket, Key, UploadId, PartNumber, Body, #{}).

-doc """
Upload one part (1-based `PartNumber`). `Opts` accepts `checksum` (as in
`put_object/5`), the upload's `sse_customer_key`, and `content_length`, which a
`{stream, Producer}` part needs. Returns `#{etag => _}`, plus `checksum` when
the store echoes one.
""".
-spec upload_part(client(), bucket(), key(), binary(), pos_integer(), body(), map()) ->
    {ok, map()} | {error, reason()}.
upload_part(Client, Bucket, Key, UploadId, PartNumber, Body, Opts) ->
    Body1 = livery_s3_request:to_body(Body),
    Query = [{<<"partNumber">>, integer_to_binary(PartNumber)}, {<<"uploadId">>, UploadId}],
    maybe
        {ok, Length} ?= livery_s3_request:length_header(Opts, Body1),
        {ok, Sums} ?= livery_s3_checksum:headers(Opts, Body1),
        {ok, Sse} ?= livery_s3_sse:customer_headers(Opts),
        Headers = Sums ++ Sse ++ Length,
        {ok, Resp} ?= request(Client, put, Bucket, Key, Query, Headers, Body1, #{}),
        on_2xx(Resp, fun(R) -> {ok, livery_s3_response:part_result(R)} end)
    end.

-doc """
Complete a multipart upload. `Parts` is `[{PartNumber, ETag}]` in order (the
ETags returned by `upload_part/6`), or `[{PartNumber, ETag, Checksums}]` for an
upload created with `checksum_algorithm`. See `complete_multipart_upload/6`.
""".
-spec complete_multipart_upload(client(), bucket(), key(), binary(), [part()]) ->
    {ok, map()} | {error, reason()}.
complete_multipart_upload(Client, Bucket, Key, UploadId, Parts) ->
    complete_multipart_upload(Client, Bucket, Key, UploadId, Parts, #{}).

-doc """
Complete a multipart upload with options. The object is created here, not by
`create_multipart_upload/4`, so this is where a conditional write applies.
`Opts` (backend-dependent, like `put_object/5`):

* `if_none_match => <<"*">>` - complete only if the key does not already exist.
* `if_match => ETag` - complete only if the current object matches `ETag`.
* `sse_customer_key` - the upload's SSE-C key, for stores or bucket policies
  that require it on completion.

Outcomes when a concurrent writer races the conditional completion:

* `412` -> `{error, precondition_failed}`: the precondition did not hold (the
  key already exists, or the `if_match` ETag no longer matches).
* `409` -> `{error, conditional_request_conflict}`: another operation raced an
  `if_none_match` completion. `UploadId` is dead; restart from
  `create_multipart_upload/4`, re-uploading the parts.
* `404` -> `{error, not_found}`: an `if_match` completion lost to a concurrent
  delete. A `404` naming a stale upload id (`NoSuchUpload`) is a different
  failure and still surfaces as an `{s3, Code, _, _}` error.

Without `if_match`/`if_none_match` the response handling is unchanged: only a
`2xx` carrying a `CompleteMultipartUploadResult` succeeds, everything else
decodes to an S3 error.
""".
-spec complete_multipart_upload(
    client(), bucket(), key(), binary(), [part()], map()
) -> {ok, map()} | {error, reason()}.
complete_multipart_upload(Client, Bucket, Key, UploadId, Parts, Opts) ->
    Body = livery_s3_request:build_complete_xml(Parts),
    Query = [{<<"uploadId">>, UploadId}],
    maybe
        {ok, Sse} ?= livery_s3_sse:customer_headers(Opts),
        Headers = livery_s3_request:conditional_headers(Opts) ++ Sse,
        {ok, Resp} ?= request(Client, post, Bucket, Key, Query, Headers, {full, Body}, #{}),
        complete_response(Resp, is_conditional_write(Opts))
    end.

-spec complete_response(livery_client:response(), boolean()) -> {ok, map()} | {error, reason()}.
complete_response(Resp, Conditional) ->
    case livery_client:status(Resp) of
        S when S >= 200, S < 300 ->
            on_result_xml(
                Resp, <<"CompleteMultipartUploadResult">>, fun livery_s3_response:complete_result/2
            );
        S when Conditional ->
            complete_conflict(S, Resp);
        _ ->
            livery_s3_response:decode_error(Resp)
    end.

%% The races AWS documents for a conditional CompleteMultipartUpload. Only
%% consulted when the request carried `if_match`/`if_none_match`, so a plain
%% completion keeps reporting NoSuchUpload and friends as regular S3 errors.
-spec complete_conflict(100..599, livery_client:response()) -> {error, reason()}.
complete_conflict(412, _Resp) ->
    {error, precondition_failed};
complete_conflict(409, _Resp) ->
    {error, conditional_request_conflict};
complete_conflict(404, Resp) ->
    case livery_s3_response:decode_error(Resp) of
        {error, {s3, <<"NoSuchUpload">>, _, _}} = E -> E;
        _ -> {error, not_found}
    end;
complete_conflict(_Status, Resp) ->
    livery_s3_response:decode_error(Resp).

%% Mirrors livery_s3_request:opt_pair/3, which drops `undefined`: the mappings
%% must key off the headers actually sent, not off the option being present.
-spec is_conditional_write(map()) -> boolean().
is_conditional_write(Opts) ->
    maps:get(if_match, Opts, undefined) =/= undefined orelse
        maps:get(if_none_match, Opts, undefined) =/= undefined.

-doc "Abort a multipart upload and discard its parts.".
-spec abort_multipart_upload(client(), bucket(), key(), binary()) -> ok | {error, reason()}.
abort_multipart_upload(Client, Bucket, Key, UploadId) ->
    Query = [{<<"uploadId">>, UploadId}],
    expect_ok(request(Client, delete, Bucket, Key, Query, [], empty, #{})).

-doc "Upload a part by copying from an existing object. See `upload_part_copy/8`.".
-spec upload_part_copy(client(), bucket(), key(), binary(), pos_integer(), bucket(), key()) ->
    {ok, map()} | {error, reason()}.
upload_part_copy(Client, Bucket, Key, UploadId, PartNumber, SrcBucket, SrcKey) ->
    upload_part_copy(Client, Bucket, Key, UploadId, PartNumber, SrcBucket, SrcKey, #{}).

-doc """
Upload a part by server-side copy from `SrcBucket/SrcKey`. `Opts`: `range =>
{Start, End}` copies a byte range of the source; `version_id` selects a source
version; `sse_customer_key` is the upload's SSE-C key and
`copy_source_sse_customer_key` the source's. Returns `#{etag => _}`.
""".
-spec upload_part_copy(
    client(), bucket(), key(), binary(), pos_integer(), bucket(), key(), map()
) -> {ok, map()} | {error, reason()}.
upload_part_copy(Client, Bucket, Key, UploadId, PartNumber, SrcBucket, SrcKey, Opts) ->
    Query = [{<<"partNumber">>, integer_to_binary(PartNumber)}, {<<"uploadId">>, UploadId}],
    maybe
        {ok, Sse} ?= livery_s3_sse:customer_headers(Opts),
        {ok, SrcSse} ?= livery_s3_sse:copy_source_headers(Opts),
        Headers =
            livery_s3_request:copy_range_headers(Opts) ++
                [
                    {<<"x-amz-copy-source">>,
                        livery_s3_request:copy_source(SrcBucket, SrcKey, Opts)}
                    | Sse ++ SrcSse
                ],
        {ok, Resp} ?= request(Client, put, Bucket, Key, Query, Headers, empty, #{}),
        on_result_xml(Resp, <<"CopyPartResult">>, fun livery_s3_response:copy_part_result/2)
    end.

-doc "List the parts uploaded so far for a multipart upload. See `list_parts/5`.".
-spec list_parts(client(), bucket(), key(), binary()) -> {ok, map()} | {error, reason()}.
list_parts(Client, Bucket, Key, UploadId) ->
    list_parts(Client, Bucket, Key, UploadId, #{}).

-doc """
List uploaded parts. `Opts`: `max_parts`, `part_number_marker`. Result: `parts`
(`#{part_number, etag, size, last_modified}`), `is_truncated`,
`next_part_number_marker`.
""".
-spec list_parts(client(), bucket(), key(), binary(), map()) -> {ok, map()} | {error, reason()}.
list_parts(Client, Bucket, Key, UploadId, Opts) ->
    Query = [{<<"uploadId">>, UploadId} | livery_s3_request:parts_query(Opts)],
    case request(Client, get, Bucket, Key, Query, [], empty, #{}) of
        {ok, Resp} -> on_2xx(Resp, fun(R) -> {ok, livery_s3_response:parse_parts(R)} end);
        {error, _} = E -> E
    end.

-doc "List in-progress multipart uploads in a bucket. See `list_multipart_uploads/3`.".
-spec list_multipart_uploads(client(), bucket()) -> {ok, map()} | {error, reason()}.
list_multipart_uploads(Client, Bucket) ->
    list_multipart_uploads(Client, Bucket, #{}).

-doc """
List in-progress multipart uploads. `Opts`: `prefix`, `delimiter`, `max_uploads`,
`key_marker`, `upload_id_marker`, `encoding_type` (as in `list_objects/3`).
Result: `uploads`
(`#{key, upload_id, initiated}`), `common_prefixes`, `is_truncated`,
`next_key_marker`, `next_upload_id_marker`.
""".
-spec list_multipart_uploads(client(), bucket(), map()) -> {ok, map()} | {error, reason()}.
list_multipart_uploads(Client, Bucket, Opts) ->
    Query = [{<<"uploads">>, <<>>} | livery_s3_request:uploads_query(Opts)],
    case request(Client, get, Bucket, undefined, Query, [], empty, #{}) of
        {ok, Resp} ->
            on_2xx(Resp, fun(R) ->
                {ok,
                    livery_s3_response:decode_listing(
                        livery_s3_response:parse_multipart_uploads(R), Opts
                    )}
            end);
        {error, _} = E ->
            E
    end.

%%====================================================================
%% Batch delete
%%====================================================================

-doc """
Delete up to 1000 objects in one request. `Keys` is a list of `Key` binaries or
`{Key, VersionId}` tuples. Result: `#{deleted => [_], errors => [_]}`.
""".
-spec delete_objects(client(), bucket(), [key() | {key(), binary()}]) ->
    {ok, map()} | {error, reason()}.
delete_objects(Client, Bucket, Keys) ->
    Body = livery_s3_request:build_delete_xml(Keys),
    Headers = [{<<"content-md5">>, base64:encode(crypto:hash(md5, Body))}],
    case
        request(Client, post, Bucket, undefined, [{<<"delete">>, <<>>}], Headers, {full, Body}, #{})
    of
        {ok, Resp} -> on_2xx(Resp, fun(R) -> {ok, livery_s3_response:parse_delete_result(R)} end);
        {error, _} = E -> E
    end.

%%====================================================================
%% Request plumbing
%%====================================================================

-spec request(
    client(),
    atom(),
    undefined | bucket(),
    undefined | key(),
    [{binary(), binary()}],
    [{binary(), binary()}],
    empty | {full, iodata()} | {stream, fun()},
    map()
) -> livery_client:result().
request(Client, Method, Bucket, Key, Query, Headers, Body, ReqOpts) ->
    #s3_client{config = Cfg, http = Http, timeout = Timeout, headers = Account} = Client,
    {Url, _Authority} = livery_s3_uri:request_target(Cfg, Bucket, Key, Query),
    Opts = ReqOpts#{headers => Headers ++ Account, body => Body, timeout => Timeout},
    livery_client:request(Http, Method, Url, Opts).

-spec on_2xx(livery_client:response(), fun((livery_client:response()) -> Ret)) ->
    Ret | {error, reason()}.
on_2xx(Resp, Fun) ->
    case livery_s3_response:ok_status(livery_client:status(Resp)) of
        true -> Fun(Resp);
        false -> livery_s3_response:decode_error(Resp)
    end.

%% Operations whose 2xx body may still carry an <Error> (copy, complete-upload):
%% succeed only when the body parses to the expected root element.
-spec on_result_xml(livery_client:response(), binary(), fun(
    (
        livery_s3_xml:tree(),
        livery_client:response()
    ) -> map()
)) -> {ok, map()} | {error, reason()}.
on_result_xml(Resp, Root, Fun) ->
    on_2xx(Resp, fun(R) ->
        case livery_s3_response:parse_body(R) of
            {ok, {Root, _, _} = Tree} -> {ok, Fun(Tree, R)};
            _ -> livery_s3_response:decode_error(R)
        end
    end).

-spec expect_ok(livery_client:result()) -> ok | {error, reason()}.
expect_ok({ok, Resp}) ->
    case livery_s3_response:ok_status(livery_client:status(Resp)) of
        true -> ok;
        false -> livery_s3_response:decode_error(Resp)
    end;
expect_ok({error, _} = E) ->
    E.
