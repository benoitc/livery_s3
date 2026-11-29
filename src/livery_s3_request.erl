%% SPDX-License-Identifier: Apache-2.0
%% Copyright 2026 Benoit Chesneau
-module(livery_s3_request).
-moduledoc """
Build the headers, query parameters and XML bodies of S3 requests.

Each `livery_s3` operation turns its options map into what S3 expects on the
wire with the functions here: write options into `content-type`,
`x-amz-meta-*` and `x-amz-tagging` headers, read options into `range` and
conditional headers, listing options into query parameters, and batch delete,
tagging, multipart completion and versioning into XML bodies. It exists so that
the facade keeps only the operations, and so that one option is always sent the
same way by every operation that takes it.

Nothing here sends a request, signs, or builds the URL: `livery_s3_uri` owns the
URL and its encoding, and `livery_s3_sigv4` signs whatever headers end up on the
request.
""".

-export([to_body/1, length_header/2, md5_headers/2]).
-export([opt_pair/3, object_write_headers/1, copy_directive_headers/1]).
-export([checksum_mode_header/1, range_headers/1, conditional_headers/1]).
-export([copy_source/3, copy_range_headers/1]).
-export([version_query/1, response_query/1, list_query/1, versions_query/1]).
-export([uploads_query/1, parts_query/1]).
-export([create_bucket_body/1, versioning_xml/1, build_delete_xml/1]).
-export([build_tagging_xml/1, build_complete_xml/1]).

-type tags() :: #{binary() => binary()}.
-type body() :: iodata() | {full, iodata()} | {stream, fun(() -> eof | {ok, binary(), fun()})}.

-define(XML_DECL, <<"<?xml version=\"1.0\" encoding=\"UTF-8\"?>">>).

%%====================================================================
%% Body and headers
%%====================================================================

-doc """
Normalise a body: iodata becomes `{full, IoData}`; `{full, _}` and `{stream, _}`
pass through.
""".
-spec to_body(body() | binary()) -> {full, iodata()} | {stream, fun()}.
to_body({stream, _} = B) -> B;
to_body({full, _} = B) -> B;
to_body(IoData) -> {full, IoData}.

-doc "Headers of the write options: content headers, storage class, ACL, tagging and metadata.".
-spec object_write_headers(map()) -> [{binary(), binary()}].
object_write_headers(Opts) ->
    lists:append([
        opt_pair(<<"content-type">>, content_type, Opts),
        opt_pair(<<"cache-control">>, cache_control, Opts),
        opt_pair(<<"content-disposition">>, content_disposition, Opts),
        opt_pair(<<"content-encoding">>, content_encoding, Opts),
        opt_pair(<<"x-amz-storage-class">>, storage_class, Opts),
        opt_pair(<<"x-amz-acl">>, acl, Opts),
        tagging_header(Opts),
        meta_headers(Opts)
    ]).

%% `tagging => #{K => V}` on a write, sent as a URL-encoded query string.
-spec tagging_header(map()) -> [{binary(), binary()}].
tagging_header(Opts) ->
    case maps:get(tagging, Opts, undefined) of
        undefined ->
            [];
        Tags ->
            Pairs = [
                <<(livery_s3_uri:encode(K))/binary, "=", (livery_s3_uri:encode(V))/binary>>
             || {K, V} <- lists:sort(maps:to_list(Tags))
            ],
            [{<<"x-amz-tagging">>, iolist_to_binary(lists:join(<<"&">>, Pairs))}]
    end.

-doc """
`REPLACE` directives when a copy supplies new metadata or tags; otherwise the
copy keeps the source's.
""".
-spec copy_directive_headers(map()) -> [{binary(), binary()}].
copy_directive_headers(Opts) ->
    replace_directive(<<"x-amz-tagging-directive">>, tagging, Opts) ++
        replace_directive(<<"x-amz-metadata-directive">>, metadata, Opts).

-spec replace_directive(binary(), atom(), map()) -> [{binary(), binary()}].
replace_directive(Header, Opt, Opts) ->
    case maps:is_key(Opt, Opts) of
        true -> [{Header, <<"REPLACE">>}];
        false -> []
    end.

-doc "`x-amz-checksum-mode` when a read asks for checksums.".
-spec checksum_mode_header(map()) -> [{binary(), binary()}].
checksum_mode_header(Opts) ->
    case maps:get(checksum_mode, Opts, false) of
        true -> [{<<"x-amz-checksum-mode">>, <<"ENABLED">>}];
        false -> []
    end.

-doc """
`[{Name, Value}]` when `Key` is set in `Opts`, `[]` otherwise; used for headers
and query parameters.
""".
-spec opt_pair(binary(), atom(), map()) -> [{binary(), binary()}].
opt_pair(Name, Key, Opts) ->
    case maps:get(Key, Opts, undefined) of
        undefined -> [];
        Value -> [{Name, Value}]
    end.

-spec meta_headers(map()) -> [{binary(), binary()}].
meta_headers(Opts) ->
    Meta = maps:get(metadata, Opts, #{}),
    [{<<"x-amz-meta-", K/binary>>, V} || {K, V} <- maps:to_list(Meta)].

-doc "`range` header of the `range` option.".
-spec range_headers(map()) -> [{binary(), binary()}].
range_headers(Opts) ->
    case maps:get(range, Opts, undefined) of
        undefined -> [];
        {Start, eof} -> [{<<"range">>, <<"bytes=", (integer_to_binary(Start))/binary, "-">>}];
        {suffix, N} -> [{<<"range">>, <<"bytes=-", (integer_to_binary(N))/binary>>}];
        {Start, End} -> [{<<"range">>, range_value(Start, End)}]
    end.

-spec range_value(non_neg_integer(), non_neg_integer()) -> binary().
range_value(Start, End) ->
    <<"bytes=", (integer_to_binary(Start))/binary, "-", (integer_to_binary(End))/binary>>.

-doc "`if-match`, `if-none-match`, `if-modified-since` and `if-unmodified-since`.".
-spec conditional_headers(map()) -> [{binary(), binary()}].
conditional_headers(Opts) ->
    lists:append([
        opt_pair(<<"if-match">>, if_match, Opts),
        opt_pair(<<"if-none-match">>, if_none_match, Opts),
        opt_pair(<<"if-modified-since">>, if_modified_since, Opts),
        opt_pair(<<"if-unmodified-since">>, if_unmodified_since, Opts)
    ]).

%% A streamed body is sent with the length the caller declares. S3 stores that
%% follow AWS refuse an upload without Content-Length, so a stream without one
%% is refused here, before anything is sent. A full body's length is known and
%% set by the transport.
-doc "The `content-length` of a streamed body, from the `content_length` option.".
-spec length_header(map(), {full, iodata()} | {stream, fun()}) ->
    {ok, [{binary(), binary()}]} | {error, term()}.
length_header(Opts, {stream, _}) ->
    case maps:get(content_length, Opts, undefined) of
        N when is_integer(N), N >= 0 -> {ok, [{<<"content-length">>, integer_to_binary(N)}]};
        undefined -> {error, content_length_required};
        Other -> {error, {invalid_content_length, Other}}
    end;
length_header(_Opts, {full, _}) ->
    {ok, []}.

-doc "`content-md5` of a full body when `content_md5 => true`.".
-spec md5_headers(map(), {full, iodata()} | {stream, fun()}) -> [{binary(), binary()}].
md5_headers(Opts, {full, Data}) ->
    case maps:get(content_md5, Opts, false) of
        true -> [{<<"content-md5">>, base64:encode(crypto:hash(md5, Data))}];
        _ -> []
    end;
md5_headers(_Opts, _Body) ->
    [].

-doc "`x-amz-copy-source` value: bucket, encoded key and version.".
-spec copy_source(binary(), binary(), map()) -> binary().
copy_source(SrcBucket, SrcKey, Opts) ->
    Base = <<"/", SrcBucket/binary, "/", (livery_s3_uri:encode_path(SrcKey))/binary>>,
    case maps:get(version_id, Opts, undefined) of
        undefined -> Base;
        V -> <<Base/binary, "?versionId=", V/binary>>
    end.

-doc "`x-amz-copy-source-range` of a part copy's `range` option.".
-spec copy_range_headers(map()) -> [{binary(), binary()}].
copy_range_headers(Opts) ->
    case maps:get(range, Opts, undefined) of
        undefined -> [];
        {Start, End} -> [{<<"x-amz-copy-source-range">>, range_value(Start, End)}]
    end.

%%====================================================================
%% Query parameters
%%====================================================================

-doc "`versionId` query parameter.".
-spec version_query(map()) -> [{binary(), binary()}].
version_query(Opts) ->
    case maps:get(version_id, Opts, undefined) of
        undefined -> [];
        V -> [{<<"versionId">>, V}]
    end.

-doc "`response-*` query parameters, which override the headers of a GET response.".
-spec response_query(map()) -> [{binary(), binary()}].
response_query(Opts) ->
    lists:append([
        opt_pair(<<"response-content-type">>, response_content_type, Opts),
        opt_pair(<<"response-content-disposition">>, response_content_disposition, Opts),
        opt_pair(<<"response-cache-control">>, response_cache_control, Opts),
        opt_pair(<<"response-content-encoding">>, response_content_encoding, Opts),
        opt_pair(<<"response-content-language">>, response_content_language, Opts),
        opt_pair(<<"response-expires">>, response_expires, Opts)
    ]).

-doc "Query parameters of `ListMultipartUploads`.".
-spec uploads_query(map()) -> [{binary(), binary()}].
uploads_query(Opts) ->
    lists:append([
        opt_pair(<<"prefix">>, prefix, Opts),
        opt_pair(<<"delimiter">>, delimiter, Opts),
        opt_pair(<<"key-marker">>, key_marker, Opts),
        opt_pair(<<"upload-id-marker">>, upload_id_marker, Opts),
        int_query(<<"max-uploads">>, max_uploads, Opts),
        encoding_query(Opts)
    ]).

-doc "Query parameters of `ListParts`.".
-spec parts_query(map()) -> [{binary(), binary()}].
parts_query(Opts) ->
    lists:append([
        int_query(<<"max-parts">>, max_parts, Opts),
        int_query(<<"part-number-marker">>, part_number_marker, Opts)
    ]).

-doc "Query parameters of `ListObjectsV2`.".
-spec list_query(map()) -> [{binary(), binary()}].
list_query(Opts) ->
    lists:append([
        opt_pair(<<"prefix">>, prefix, Opts),
        opt_pair(<<"delimiter">>, delimiter, Opts),
        opt_pair(<<"start-after">>, start_after, Opts),
        opt_pair(<<"continuation-token">>, continuation_token, Opts),
        int_query(<<"max-keys">>, max_keys, Opts),
        encoding_query(Opts)
    ]).

-doc "Query parameters of `ListObjectVersions`.".
-spec versions_query(map()) -> [{binary(), binary()}].
versions_query(Opts) ->
    lists:append([
        opt_pair(<<"prefix">>, prefix, Opts),
        opt_pair(<<"delimiter">>, delimiter, Opts),
        opt_pair(<<"key-marker">>, key_marker, Opts),
        opt_pair(<<"version-id-marker">>, version_id_marker, Opts),
        int_query(<<"max-keys">>, max_keys, Opts),
        encoding_query(Opts)
    ]).

-spec encoding_query(map()) -> [{binary(), binary()}].
encoding_query(Opts) ->
    case maps:get(encoding_type, Opts, undefined) of
        undefined -> [];
        url -> [{<<"encoding-type">>, <<"url">>}]
    end.

-spec int_query(binary(), atom(), map()) -> [{binary(), binary()}].
int_query(Name, Key, Opts) ->
    case maps:get(Key, Opts, undefined) of
        undefined -> [];
        N -> [{Name, integer_to_binary(N)}]
    end.

%%====================================================================
%% XML request bodies
%%====================================================================

-doc "`CreateBucketConfiguration` body for a `location_constraint`, or an empty body.".
-spec create_bucket_body(map()) -> binary().
create_bucket_body(Opts) ->
    case maps:get(location_constraint, Opts, undefined) of
        undefined ->
            <<>>;
        Region ->
            <<
                ?XML_DECL/binary,
                "<CreateBucketConfiguration><LocationConstraint>",
                Region/binary,
                "</LocationConstraint></CreateBucketConfiguration>"
            >>
    end.

-doc "`Delete` body of a batch delete, keys escaped.".
-spec build_delete_xml([binary() | {binary(), binary()}]) -> binary().
build_delete_xml(Keys) ->
    Objects = <<<<(delete_object_xml(K))/binary>> || K <- Keys>>,
    <<?XML_DECL/binary, "<Delete>", Objects/binary, "<Quiet>false</Quiet></Delete>">>.

-spec delete_object_xml(binary() | {binary(), binary()}) -> binary().
delete_object_xml({Key, VersionId}) ->
    <<
        "<Object><Key>",
        (xml_escape(Key))/binary,
        "</Key><VersionId>",
        (xml_escape(VersionId))/binary,
        "</VersionId></Object>"
    >>;
delete_object_xml(Key) when is_binary(Key) ->
    <<"<Object><Key>", (xml_escape(Key))/binary, "</Key></Object>">>.

-doc "`Tagging` body, tags sorted and escaped.".
-spec build_tagging_xml(tags()) -> binary().
build_tagging_xml(Tags) ->
    Items = <<
        <<"<Tag><Key>", (xml_escape(K))/binary, "</Key><Value>", (xml_escape(V))/binary,
            "</Value></Tag>">>
     || {K, V} <- lists:sort(maps:to_list(Tags))
    >>,
    <<?XML_DECL/binary, "<Tagging><TagSet>", Items/binary, "</TagSet></Tagging>">>.

-doc "`VersioningConfiguration` body.".
-spec versioning_xml(enabled | suspended) -> binary().
versioning_xml(State) ->
    Status =
        case State of
            enabled -> <<"Enabled">>;
            suspended -> <<"Suspended">>
        end,
    <<
        ?XML_DECL/binary,
        "<VersioningConfiguration><Status>",
        Status/binary,
        "</Status></VersioningConfiguration>"
    >>.

-doc "`CompleteMultipartUpload` body: part numbers, quoted ETags and checksums.".
-spec build_complete_xml([livery_s3:part()]) -> binary().
build_complete_xml(Parts) ->
    Items = <<<<(part_xml(P))/binary>> || P <- Parts>>,
    <<?XML_DECL/binary, "<CompleteMultipartUpload>", Items/binary, "</CompleteMultipartUpload>">>.

-spec part_xml(livery_s3:part()) -> binary().
part_xml({Num, ETag}) ->
    part_xml({Num, ETag, #{}});
part_xml({Num, ETag, Checksums}) ->
    <<
        "<Part><PartNumber>",
        (integer_to_binary(Num))/binary,
        "</PartNumber><ETag>",
        (ensure_quoted(ETag))/binary,
        "</ETag>",
        (livery_s3_checksum:part_xml(Checksums))/binary,
        "</Part>"
    >>.

-spec ensure_quoted(binary()) -> binary().
ensure_quoted(<<$", _/binary>> = B) -> B;
ensure_quoted(B) -> <<$", B/binary, $">>.

-spec xml_escape(binary()) -> binary().
xml_escape(B) ->
    <<<<(escape_char(C))/binary>> || <<C>> <= B>>.

-spec escape_char(byte()) -> binary().
escape_char($&) -> <<"&amp;">>;
escape_char($<) -> <<"&lt;">>;
escape_char($>) -> <<"&gt;">>;
escape_char($") -> <<"&quot;">>;
escape_char($') -> <<"&apos;">>;
escape_char(C) -> <<C>>.
