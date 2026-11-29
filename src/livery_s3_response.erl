%% SPDX-License-Identifier: Apache-2.0
%% Copyright 2026 Benoit Chesneau
-module(livery_s3_response).
-moduledoc """
Turn S3 responses into the results `livery_s3` returns.

`livery_s3` sends a request and hands the response here: an error status
becomes `{error, {s3, Code, Message, Info}}`, object headers become a result
map (ETag, metadata, checksums, version, encryption), and XML listings become
maps of plain values. It exists so that the facade keeps only the operations,
and so that every operation decodes the same S3 field the same way.

Nothing here sends a request or reads the client. The XML itself is parsed by
`livery_s3_xml`; this module maps the parsed tree to result fields.
""".

-export([ok_status/1, decode_error/1, body_binary/1, parse_body/1]).
-export([write_result/1, read_result/2, object_meta/1, part_result/1]).
-export([copy_result/2, copy_part_result/2, complete_result/2]).
-export([bucket_location/1, versioning/1, upload_id/1, parse_tagging/1]).
-export([parse_list_buckets/1, parse_list_objects/1, parse_versions/1]).
-export([parse_parts/1, parse_multipart_uploads/1, parse_delete_result/1]).
-export([decode_listing/2]).

%%====================================================================
%% Status and errors
%%====================================================================

-doc "True for a 2xx status.".
-spec ok_status(100..599) -> boolean().
ok_status(S) -> S >= 200 andalso S < 300.

-doc "Decode a non-2xx response: the S3 error body when there is one, else the status.".
-spec decode_error(livery_client:response()) -> {error, livery_s3:reason()}.
decode_error(Resp) ->
    Status = livery_client:status(Resp),
    Body = body_binary(Resp),
    case Body =/= <<>> andalso livery_s3_xml:parse(Body) of
        {ok, Tree} ->
            Code = default(livery_s3_xml:text(Tree, <<"Code">>), integer_to_binary(Status)),
            Msg = default(livery_s3_xml:text(Tree, <<"Message">>), <<>>),
            ReqId = livery_s3_xml:text(Tree, <<"RequestId">>),
            {error, {s3, Code, Msg, #{status => Status, request_id => ReqId}}};
        _ ->
            {error, {s3, integer_to_binary(Status), Body, #{status => Status}}}
    end.

-doc "The whole response body, reading a streamed one to the end.".
-spec body_binary(livery_client:response()) -> binary().
body_binary(Resp) ->
    case livery_client:body(Resp) of
        {full, B} ->
            B;
        {stream, Reader} ->
            case livery_client:read_body(Reader) of
                {ok, B} -> B;
                {error, _} -> <<>>
            end
    end.

-doc "Parse the response body as XML.".
-spec parse_body(livery_client:response()) -> {ok, livery_s3_xml:tree()} | {error, term()}.
parse_body(Resp) ->
    livery_s3_xml:parse(body_binary(Resp)).

%%====================================================================
%% Object results
%%====================================================================

-doc "Result of a write: the ETag, plus version, checksums and encryption fields.".
-spec write_result(livery_client:response()) -> map().
write_result(Resp) ->
    add_response_fields(#{etag => unquote(livery_client:header(<<"etag">>, Resp, <<>>))}, Resp).

-doc "Result of a read: the object metadata and the body, streamed when `Stream` is `true`.".
-spec read_result(livery_client:response(), boolean()) -> map().
read_result(Resp, true) ->
    (object_meta(Resp))#{body => livery_client:body(Resp)};
read_result(Resp, false) ->
    {full, Bin} = livery_client:body(Resp),
    (object_meta(Resp))#{body => Bin}.

-doc """
Object metadata from the response headers: content type and length, ETag, last
modified, `x-amz-meta-*`, version, checksums and encryption.
""".
-spec object_meta(livery_client:response()) -> map().
object_meta(Resp) ->
    Base = #{metadata => meta_from_headers(Resp)},
    With = [
        {content_type, <<"content-type">>},
        {last_modified, <<"last-modified">>}
    ],
    M1 = lists:foldl(
        fun({Field, Header}, Acc) ->
            case livery_client:header(Header, Resp, undefined) of
                undefined -> Acc;
                V -> Acc#{Field => V}
            end
        end,
        Base,
        With
    ),
    M2 =
        case livery_client:header(<<"content-length">>, Resp, undefined) of
            undefined -> M1;
            Len -> M1#{content_length => binary_to_integer(Len)}
        end,
    M3 =
        case livery_client:header(<<"etag">>, Resp, undefined) of
            undefined -> M2;
            ETag -> M2#{etag => unquote(ETag)}
        end,
    add_response_fields(M3, Resp).

%% Fields every object-level result may carry, read from response headers.
-spec add_response_fields(map(), livery_client:response()) -> map().
add_response_fields(Map, Resp) ->
    Sse = livery_s3_sse:from_headers(livery_client:headers(Resp)),
    maps:merge(add_checksum(add_version(Map, Resp), Resp), Sse).

-spec add_checksum(map(), livery_client:response()) -> map().
add_checksum(Map, Resp) ->
    case livery_s3_checksum:from_headers(livery_client:headers(Resp)) of
        Empty when map_size(Empty) =:= 0 -> Map;
        Sums -> Map#{checksum => Sums}
    end.

-spec add_version(map(), livery_client:response()) -> map().
add_version(Map, Resp) ->
    case livery_client:header(<<"x-amz-version-id">>, Resp, undefined) of
        undefined -> Map;
        V -> Map#{version_id => V}
    end.

-spec meta_from_headers(livery_client:response()) -> #{binary() => binary()}.
meta_from_headers(Resp) ->
    Prefix = <<"x-amz-meta-">>,
    PL = byte_size(Prefix),
    lists:foldl(
        fun({Name, Value}, Acc) ->
            Lower = string:lowercase(Name),
            case is_prefix(Prefix, Lower) of
                true -> Acc#{binary:part(Lower, PL, byte_size(Lower) - PL) => Value};
                false -> Acc
            end
        end,
        #{},
        livery_client:headers(Resp)
    ).

-doc "Region of a `GetBucketLocation` response; an empty constraint is `us-east-1`.".
-spec bucket_location(livery_client:response()) -> binary().
bucket_location(Resp) ->
    {ok, Tree} = parse_body(Resp),
    location_region(livery_s3_xml:node_text(Tree)).

-doc "Versioning state of a bucket: `enabled`, `suspended` or `none`.".
-spec versioning(livery_client:response()) -> enabled | suspended | none.
versioning(Resp) ->
    {ok, Tree} = parse_body(Resp),
    versioning_status(livery_s3_xml:text(Tree, <<"Status">>)).

-doc "Upload id of a `CreateMultipartUpload` response.".
-spec upload_id(livery_client:response()) -> binary().
upload_id(Resp) ->
    {ok, Tree} = parse_body(Resp),
    livery_s3_xml:text(Tree, <<"UploadId">>).

-doc "Result of an uploaded part: its ETag and checksums.".
-spec part_result(livery_client:response()) -> map().
part_result(Resp) ->
    add_checksum(#{etag => unquote(livery_client:header(<<"etag">>, Resp, <<>>))}, Resp).

-doc "Result of `CopyObject`: the ETag from the body, other fields from the headers.".
-spec copy_result(livery_s3_xml:tree(), livery_client:response()) -> map().
copy_result(Tree, Resp) ->
    add_response_fields(
        #{etag => unquote(default(livery_s3_xml:text(Tree, <<"ETag">>), <<>>))}, Resp
    ).

-doc "Result of `CompleteMultipartUpload`: ETag, location and checksums.".
-spec complete_result(livery_s3_xml:tree(), livery_client:response()) -> map().
complete_result(Tree, Resp) ->
    Base = #{
        etag => unquote(default(livery_s3_xml:text(Tree, <<"ETag">>), <<>>)),
        location => livery_s3_xml:text(Tree, <<"Location">>)
    },
    add_body_checksum(add_response_fields(Base, Resp), Tree).

%% CompleteMultipartUpload returns the composite checksum in the XML body.
-spec add_body_checksum(map(), livery_s3_xml:tree()) -> map().
add_body_checksum(Map, Tree) ->
    Found = [
        {Alg, V}
     || {Alg, El} <- [
            {crc32, <<"ChecksumCRC32">>},
            {crc32c, <<"ChecksumCRC32C">>},
            {sha1, <<"ChecksumSHA1">>},
            {sha256, <<"ChecksumSHA256">>}
        ],
        V <- [livery_s3_xml:text(Tree, El)],
        V =/= undefined
    ],
    case Found of
        [] -> Map;
        _ -> Map#{checksum => maps:merge(maps:get(checksum, Map, #{}), maps:from_list(Found))}
    end.

-doc "Result of `UploadPartCopy`: the part's ETag.".
-spec copy_part_result(livery_s3_xml:tree(), livery_client:response()) -> map().
copy_part_result(Tree, _Resp) ->
    #{etag => unquote(default(livery_s3_xml:text(Tree, <<"ETag">>), <<>>))}.

%%====================================================================
%% Bucket and listing results
%%====================================================================

-doc "Buckets of a `ListBuckets` response.".
-spec parse_list_buckets(livery_client:response()) -> {ok, [map()]} | {error, livery_s3:reason()}.
parse_list_buckets(Resp) ->
    {ok, Tree} = parse_body(Resp),
    Buckets =
        case livery_s3_xml:child(Tree, <<"Buckets">>) of
            undefined ->
                [];
            Node ->
                [
                    #{
                        name => livery_s3_xml:text(B, <<"Name">>),
                        creation_date => livery_s3_xml:text(B, <<"CreationDate">>)
                    }
                 || B <- livery_s3_xml:children(Node, <<"Bucket">>)
                ]
        end,
    {ok, Buckets}.

-doc "Objects, common prefixes and continuation token of a `ListObjectsV2` response.".
-spec parse_list_objects(livery_client:response()) -> map().
parse_list_objects(Resp) ->
    {ok, Tree} = parse_body(Resp),
    Objects = [
        #{
            key => livery_s3_xml:text(N, <<"Key">>),
            size => to_int(livery_s3_xml:text(N, <<"Size">>)),
            etag => unquote(default(livery_s3_xml:text(N, <<"ETag">>), <<>>)),
            last_modified => livery_s3_xml:text(N, <<"LastModified">>)
        }
     || N <- livery_s3_xml:children(Tree, <<"Contents">>)
    ],
    Prefixes = [
        livery_s3_xml:text(N, <<"Prefix">>)
     || N <- livery_s3_xml:children(Tree, <<"CommonPrefixes">>)
    ],
    #{
        objects => Objects,
        common_prefixes => Prefixes,
        is_truncated => to_bool(livery_s3_xml:text(Tree, <<"IsTruncated">>)),
        next_continuation_token => livery_s3_xml:text(Tree, <<"NextContinuationToken">>)
    }.

-doc "Versions, delete markers and markers of a `ListObjectVersions` response.".
-spec parse_versions(livery_client:response()) -> map().
parse_versions(Resp) ->
    {ok, Tree} = parse_body(Resp),
    Versions = [
        #{
            key => livery_s3_xml:text(N, <<"Key">>),
            version_id => livery_s3_xml:text(N, <<"VersionId">>),
            is_latest => to_bool(livery_s3_xml:text(N, <<"IsLatest">>)),
            etag => unquote(default(livery_s3_xml:text(N, <<"ETag">>), <<>>)),
            size => to_int(livery_s3_xml:text(N, <<"Size">>)),
            last_modified => livery_s3_xml:text(N, <<"LastModified">>)
        }
     || N <- livery_s3_xml:children(Tree, <<"Version">>)
    ],
    DeleteMarkers = [
        #{
            key => livery_s3_xml:text(N, <<"Key">>),
            version_id => livery_s3_xml:text(N, <<"VersionId">>),
            is_latest => to_bool(livery_s3_xml:text(N, <<"IsLatest">>)),
            last_modified => livery_s3_xml:text(N, <<"LastModified">>)
        }
     || N <- livery_s3_xml:children(Tree, <<"DeleteMarker">>)
    ],
    #{
        versions => Versions,
        delete_markers => DeleteMarkers,
        is_truncated => to_bool(livery_s3_xml:text(Tree, <<"IsTruncated">>)),
        next_key_marker => livery_s3_xml:text(Tree, <<"NextKeyMarker">>),
        next_version_id_marker => livery_s3_xml:text(Tree, <<"NextVersionIdMarker">>)
    }.

-doc "Deleted keys and per-key errors of a `DeleteObjects` response.".
-spec parse_delete_result(livery_client:response()) -> map().
parse_delete_result(Resp) ->
    {ok, Tree} = parse_body(Resp),
    Deleted = [
        add_marker(#{key => livery_s3_xml:text(N, <<"Key">>)}, N)
     || N <- livery_s3_xml:children(Tree, <<"Deleted">>)
    ],
    Errors = [
        #{
            key => livery_s3_xml:text(N, <<"Key">>),
            code => livery_s3_xml:text(N, <<"Code">>),
            message => livery_s3_xml:text(N, <<"Message">>)
        }
     || N <- livery_s3_xml:children(Tree, <<"Error">>)
    ],
    #{deleted => Deleted, errors => Errors}.

-spec add_marker(map(), livery_s3_xml:tree()) -> map().
add_marker(Map, Node) ->
    case livery_s3_xml:text(Node, <<"VersionId">>) of
        undefined -> Map;
        V -> Map#{version_id => V}
    end.

-doc "Parts and marker of a `ListParts` response.".
-spec parse_parts(livery_client:response()) -> map().
parse_parts(Resp) ->
    {ok, Tree} = parse_body(Resp),
    Parts = [
        #{
            part_number => to_int(livery_s3_xml:text(N, <<"PartNumber">>)),
            etag => unquote(default(livery_s3_xml:text(N, <<"ETag">>), <<>>)),
            size => to_int(livery_s3_xml:text(N, <<"Size">>)),
            last_modified => livery_s3_xml:text(N, <<"LastModified">>)
        }
     || N <- livery_s3_xml:children(Tree, <<"Part">>)
    ],
    #{
        parts => Parts,
        is_truncated => to_bool(livery_s3_xml:text(Tree, <<"IsTruncated">>)),
        next_part_number_marker => livery_s3_xml:text(Tree, <<"NextPartNumberMarker">>)
    }.

-doc "Uploads, common prefixes and markers of a `ListMultipartUploads` response.".
-spec parse_multipart_uploads(livery_client:response()) -> map().
parse_multipart_uploads(Resp) ->
    {ok, Tree} = parse_body(Resp),
    Uploads = [
        #{
            key => livery_s3_xml:text(N, <<"Key">>),
            upload_id => livery_s3_xml:text(N, <<"UploadId">>),
            initiated => livery_s3_xml:text(N, <<"Initiated">>)
        }
     || N <- livery_s3_xml:children(Tree, <<"Upload">>)
    ],
    Prefixes = [
        livery_s3_xml:text(N, <<"Prefix">>)
     || N <- livery_s3_xml:children(Tree, <<"CommonPrefixes">>)
    ],
    #{
        uploads => Uploads,
        common_prefixes => Prefixes,
        is_truncated => to_bool(livery_s3_xml:text(Tree, <<"IsTruncated">>)),
        next_key_marker => livery_s3_xml:text(Tree, <<"NextKeyMarker">>),
        next_upload_id_marker => livery_s3_xml:text(Tree, <<"NextUploadIdMarker">>)
    }.

-spec location_region(binary()) -> binary().
location_region(<<>>) -> <<"us-east-1">>;
location_region(Region) -> Region.

-spec versioning_status(undefined | binary()) -> enabled | suspended | none.
versioning_status(<<"Enabled">>) -> enabled;
versioning_status(<<"Suspended">>) -> suspended;
versioning_status(_) -> none.

-doc "Tag set of a `GetObjectTagging` response, as a map.".
-spec parse_tagging(livery_client:response()) -> #{binary() => binary()}.
parse_tagging(Resp) ->
    {ok, Tree} = parse_body(Resp),
    TagSet = default(livery_s3_xml:child(Tree, <<"TagSet">>), {<<"TagSet">>, [], []}),
    maps:from_list([
        {livery_s3_xml:text(T, <<"Key">>), default(livery_s3_xml:text(T, <<"Value">>), <<>>)}
     || T <- livery_s3_xml:children(TagSet, <<"Tag">>)
    ]).

%% Under `encoding_type => url` the store returns keys URL-encoded; give the
%% caller the original keys.
-doc "Decode URL-encoded keys and prefixes when the listing asked for `encoding_type => url`.".
-spec decode_listing(map(), map()) -> map().
decode_listing(Result, #{encoding_type := url}) ->
    Dec = fun livery_s3_uri:decode/1,
    DecKey = fun(M) -> maps:update_with(key, fun decode_opt/1, M) end,
    maps:map(
        fun
            (List, Items) when
                List =:= objects; List =:= versions; List =:= delete_markers; List =:= uploads
            ->
                [DecKey(I) || I <- Items];
            (common_prefixes, Ps) ->
                [Dec(P) || P <- Ps];
            (next_key_marker, M) ->
                decode_opt(M);
            (_, V) ->
                V
        end,
        Result
    );
decode_listing(Result, _Opts) ->
    Result.

-spec decode_opt(undefined | binary()) -> undefined | binary().
decode_opt(undefined) -> undefined;
decode_opt(B) -> livery_s3_uri:decode(B).

%%====================================================================
%% Small utilities
%%====================================================================

-spec unquote(binary()) -> binary().
unquote(<<$", Rest/binary>>) when byte_size(Rest) >= 1 ->
    N = byte_size(Rest) - 1,
    case Rest of
        <<Inner:N/binary, $">> -> Inner;
        _ -> <<$", Rest/binary>>
    end;
unquote(B) ->
    B.

-spec default(undefined | T, T) -> T.
default(undefined, D) -> D;
default(V, _) -> V.

-spec to_int(undefined | binary()) -> undefined | integer().
to_int(undefined) -> undefined;
to_int(B) -> binary_to_integer(B).

-spec to_bool(undefined | binary()) -> boolean().
to_bool(<<"true">>) -> true;
to_bool(_) -> false.

-spec is_prefix(binary(), binary()) -> boolean().
is_prefix(Prefix, Bin) ->
    PL = byte_size(Prefix),
    byte_size(Bin) >= PL andalso binary:part(Bin, 0, PL) =:= Prefix.
