# How it works

This page gives you the mental model of a livery_s3 client: what the client
value holds, what happens to a request between your call and the network, and
where each result or error comes from. Read it when a request does not do what
you expect, or before you change the library. For the list of operations and
their options, see [Features](features.md).

## The client is a configured livery client

`livery_s3:new/1` runs once. It parses the endpoint, prepares the credentials
and builds one `livery_client` with a stack of layers. The value it returns is
immutable and safe to share between processes; every operation reuses it.

A layer wraps the next one: it can change the request on the way in, the
response on the way out, or call the next layer again. livery_s3 builds the
stack outermost to innermost:

```text
your call
  |
  v
concurrency       optional  `concurrency => N`; over the cap: {error, overloaded}
circuit_breaker   optional  `circuit_breaker => true`; open: {error, circuit_open}
redirect          default   follows an AWS region redirect once (livery_s3_redirect)
retry             default   retries transient failures (livery's retry layer)
balance           optional  `endpoints => [...]`; picks a healthy endpoint
signing           always    AWS Signature V4 (livery_s3_sigv4)
  |
  v
adapter           livery_client_hackney by default (`adapter` option)
```

The order matters:

- Redirect sits outside retry, so a call follows at most one redirect, and the
  retries happen inside each attempt.
- Retry sits outside balance, so a retried request can land on another endpoint.
- Signing is innermost, so every attempt, retried or redirected, is signed again
  with a fresh `x-amz-date`.

Below the stack, the adapter sends the request. By default it is livery's
hackney adapter. hackney is not a dependency of livery_s3: it comes with
livery, which starts it. You tune it with `adapter_opts => #{hackney => Opts}`
(pools, TLS), or replace it with the `adapter` option. The `timeout` option
travels with each request; the hackney adapter applies it as `recv_timeout`.

`circuit_breaker` and `endpoints` keep state in ETS and need the `livery`
application started; `application:ensure_all_started(livery_s3)` starts it.
Retry, redirect and concurrency need nothing.

If you pass `stack => Layers`, it replaces everything above signing, region
redirects included. Add `{livery_s3_redirect, #{max => 1}}` to your stack to
keep them.

There is no timeout layer: livery's `timeout/1` runs the request in a separate
process, which breaks streamed downloads. The `timeout` option bounds each wait
for data from the store instead, so with retries the total time can be longer.

## The path of one request

Take `livery_s3:put_object(C, <<"photos">>, <<"cat.jpg">>, Bytes, Opts)`:

1. The operation turns `Opts` into headers with `livery_s3_request`
   (`content-type`, `x-amz-meta-*`, `x-amz-tagging`, checksums, encryption).
2. `livery_s3_uri` builds the absolute URL: the bucket in the path (or in the
   host with `addressing => virtual`), the key percent-encoded.
3. The request goes down the stack. The signing layer computes the payload
   hash, sets `host`, `x-amz-date` and `x-amz-content-sha256`, signs `host` and
   every `x-amz-*` header, and adds `authorization`.
4. The transport sends it. The response comes back up through the layers.
5. The operation hands the response to `livery_s3_response`, which turns it
   into `{ok, #{etag => ..., ...}}` or an error.

## Why one module owns URL encoding

SigV4 signs a canonical form of the request, and S3 recomputes it from the bytes
it receives. If the signed form and the sent form differ by a single
percent-encoded byte, S3 answers `SignatureDoesNotMatch`.

`livery_s3_uri` is the only place that encodes paths and query strings. The
signing layer does not rebuild them: it reads the path and query back out of
the URL that `livery_s3_uri` built. So the signed and sent forms cannot differ.
If you add an operation, build its URL with `livery_s3_uri`, never by hand.

The payload hash is the SHA-256 of a full body, the hash of the empty string
for no body, and `UNSIGNED-PAYLOAD` for a streamed body, which cannot be hashed
before it is sent.

## Where results and errors come from

Every operation returns `ok`, `{ok, Result}` or `{error, Reason}`.

| Reason | Comes from |
|---|---|
| `{s3, Code, Message, #{status, request_id}}` | An S3 error body, decoded by `livery_s3_response:decode_error/1` |
| `not_found` | A `404` on `head_object` or `head_bucket`, which carry no body; or an `if_match` multipart completion whose object was deleted |
| `not_modified`, `precondition_failed` | A conditional read or write whose condition did not hold (`304`, `412`) |
| `conditional_request_conflict` | A conditional multipart completion that raced another write (`409`) |
| `overloaded`, `circuit_open` | The concurrency and circuit breaker layers |
| `content_length_required` | A streamed upload without `content_length`, refused before sending |
| anything else | The transport (connection refused, timeout, ...) |

On `complete_multipart_upload`, the conditional reasons apply only when you pass
`if_match` or `if_none_match`; without one, the same status decodes as an S3
error.

## Credentials are resolved on every request

`new/1` turns the `credentials` option into a handle with
`livery_s3_credentials:prepare/1`:

- Static keys, `env` and `{file, Profile}` are read once into a fixed handle.
- `imds`, `{web_identity, _}` and custom funs become a dynamic handle. Their
  credentials expire, so the signing layer asks for them on every request.
  `livery_s3_credentials_store` keeps them in ETS and refreshes them 300
  seconds before they expire, with one fetch for all callers. It runs under
  the `livery_s3` application, so start it before using these providers.
- `anonymous` has no credentials: requests go out unsigned.

## Addressing

With `addressing => path`, the default, the bucket is the first path segment:
`https://host/bucket/key`. Every S3-compatible store accepts it. With
`addressing => virtual` the bucket is part of the host:
`https://bucket.host/key`, the AWS default.

A region redirect that moves the request to another host only works with
virtual addressing, because AWS names the new host for the bucket. Single-region
stores never send redirects.

## Streaming

- Downloads: `get_object(..., #{stream => true})` returns `{stream, Reader}`;
  you read it with `livery_client:read_body/1`.
- Uploads: a `{stream, Producer}` body needs `content_length`, because AWS and
  RustFS refuse an upload without one. A streamed body is never retried: it
  cannot be replayed.

## Stores differ

AWS, Garage, RustFS, MinIO and Ceph each implement a different part of S3. A
feature the store lacks returns `{error, {s3, <<"NotImplemented">>, _, _}}`
rather than crashing. The integration suite records what each store it is run
against supports, in its capability table.

## Where to go next

- [Features](features.md): every operation and option.
- [Contributing](../CONTRIBUTING.md): where each part lives and how to test a
  change.
