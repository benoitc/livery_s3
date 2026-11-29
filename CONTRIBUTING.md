# Contributing

This guide is for you if you want to change livery_s3: fix a bug, add an S3
operation or option, or support another store. It tells you where each part
lives, which test covers it, and how to check your change. Read
[How it works](docs/how-it-works.md) first if you have not: it explains the
layer stack and the request path this guide refers to.

## Set up

You need Erlang/OTP 28 or 29, rebar3, and cmake with a C compiler (the
`instrument` dependency of livery builds a NIF). Docker is needed only for
the integration suite.

```bash
rebar3 compile
make check          # compile, xref, dialyzer, lint, fmt check, eunit
```

To work on livery at the same time, point a checkout at your copy:

```bash
mkdir -p _checkouts
ln -s ../../livery _checkouts/livery
```

`_checkouts/` is ignored by git. Release livery before a livery_s3 change
relies on it: `rebar.config` takes livery from Hex.

## Check a change

```bash
rebar3 fmt          # format first; CI rejects unformatted code
make check          # the offline gate: the checks CI runs, without the stores
make test           # integration suite against Garage in Docker
make test-rustfs    # the same suite against RustFS
make test-all       # both
```

The offline tests need no network. The integration suite skips itself when no
store is reachable, so run `make test-all` before you open a pull request that
changes what is sent to S3.

## Where things live

| Module | Role | Read it when you change |
|---|---|---|
| `livery_s3` | The facade: `new/1`, the layer stack, every operation | an operation, an option, the default stack |
| `livery_s3_request` | Headers, query parameters and XML bodies built from options | how an option is sent |
| `livery_s3_response` | Errors and result maps decoded from responses | what an operation returns |
| `livery_s3_uri` | URL building and percent-encoding, the only encoder | addressing, key encoding |
| `livery_s3_sigv4` | The signing layer, presigned URLs and POST policies | anything signed |
| `livery_s3_xml` | XML responses to a light tree, with lookup helpers | XML parsing |
| `livery_s3_redirect` | The region-redirect layer | redirect handling |
| `livery_s3_credentials` | Credential providers | where credentials come from |
| `livery_s3_credentials_store` | Cache and refresh of expiring credentials | refresh timing |
| `livery_s3_checksum`, `livery_s3_sse` | Checksum and encryption headers and fields | those features |
| `livery_s3_app`, `livery_s3_sup` | Start the credential cache | application start |

`livery_s3` is organised in sections, each under a banner comment:
Construction, Objects, Object tagging, Buckets, Versioning, Multipart, Batch
delete, and Request plumbing (send a request, check the status). An operation
stays short because the option handling and decoding live in
`livery_s3_request` and `livery_s3_response`.

## Where the tests are

| Test | Covers |
|---|---|
| `livery_s3_tests` | Every operation through the fake adapter, retry, circuit breaker, concurrency, redirects, the layer order |
| `livery_s3_sigv4_tests` | Signing, against AWS's published S3 worked examples |
| `livery_s3_post_tests` | Presigned POST policies |
| `livery_s3_uri_tests`, `livery_s3_encoding_tests` | Encoding, and URL-encoded listings |
| `livery_s3_xml_tests` | XML parsing |
| `livery_s3_credentials_tests`, `livery_s3_anonymous_tests` | Providers, the cache, unsigned requests |
| `livery_s3_checksum_tests`, `livery_s3_sse_tests`, `livery_s3_tagging_tests`, `livery_s3_account_tests`, `livery_s3_stream_upload_tests` | One feature each |
| `livery_s3_docs_tests` | The Erlang code blocks in the docs parse and call functions that exist |
| `livery_s3_integration_SUITE` | A real lifecycle against Garage or RustFS |

Two helpers make offline tests short:

- `livery_s3_fake_adapter` replaces the transport. It sends the signed request
  to `test_pid` and returns the response you give it.
- `livery_s3_test_util` builds a client over it: `run/2` returns the request
  that was sent and the operation's result.

```erlang
{Req, Result} = livery_s3_test_util:run(
    livery_s3_test_util:resp(200, [{<<"ETag">>, <<"\"e\"">>}], <<>>),
    fun(C) -> livery_s3:put_object(C, <<"b">>, <<"k">>, <<"data">>) end
).
```

## If you want to...

### Add an S3 operation

1. Add the function and its export to the matching section of
   `src/livery_s3.erl`, with a `-doc` and a `-spec`.
2. Build its options with `livery_s3_request`; add a builder there if the
   operation takes a new option.
3. Call `request/8` with the bucket, key and query; `livery_s3_uri` builds the
   URL. Never build a URL or query string by hand.
4. Decode the response in `livery_s3_response`; parse XML with `livery_s3_xml`.
5. Test it offline in `test/livery_s3_tests.erl` or a feature test module,
   then in `test/livery_s3_integration_SUITE.erl`. If a store lacks the
   feature, add a capability to `capabilities/1` in the suite so the test
   skips there.
6. Document it in `docs/features.md` and list it in the README features.

### Add a request option or header

Add it to the builder in `src/livery_s3_request.erl` that the operation
already calls (`object_write_headers/1`, `conditional_headers/1`,
`list_query/1`, ...). Headers named `x-amz-*` are signed automatically.
Document the option on the operation's `-doc` and in `docs/features.md`.

### Change what an operation returns

The decoders are in `src/livery_s3_response.erl`. A field added there shows up
in every operation that uses the decoder: check `object_meta/1` and
`add_response_fields/2` before changing them.

### Add a credential provider

Add a clause to `livery_s3_credentials:prepare/1`, returning a fixed handle
for credentials that do not expire or a dynamic one for credentials that do.
If `default` should try it, add it to `resolve_default/0`, which tries the
environment, web identity, the shared config file, then IMDS, in that order.
Test it in `test/livery_s3_credentials_tests.erl` and document it in
`docs/features.md` under Credentials.

### Run the integration suite against another store

1. Add `test/docker/<store>-up.sh` and `<store>-down.sh`, modelled on the
   RustFS ones.
2. Add a `Makefile` target that sets `LIVERY_S3_BACKEND` and the
   `LIVERY_S3_*` connection variables.
3. Add a `capabilities/1` clause in `test/livery_s3_integration_SUITE.erl`.
4. Add the store to the integration matrix in `.github/workflows/ci.yml`.

### Debug a `SignatureDoesNotMatch`

The store computed a different canonical request than the signer. Look at the
path and query first: the signer reads them from the URL `livery_s3_uri` built,
so an encoding difference starts there. Reproduce the signature with
`livery_s3_sigv4:authorization/1` and the inputs from the failing request; the
worked examples in `test/livery_s3_sigv4_tests.erl` show the inputs it takes.

### Follow a request through the client

Build a client with `adapter => livery_s3_fake_adapter` and
`adapter_opts => #{test_pid => self(), response => ...}`. The adapter sends you
`{s3_request, Req}` with the request exactly as signed: method, URL, headers
and body.

### Change the retry or resilience defaults

`?DEFAULT_RETRY` and the layer builders are in the Construction section of
`src/livery_s3.erl`. The tests are in the "Resilience" section of
`test/livery_s3_tests.erl`; `stack_order_test` pins the layer order. Update the
`new/1` doc, `docs/how-it-works.md` and `docs/features.md` with it.

## Conventions

- Run `rebar3 fmt` before you commit. A new elvis exception goes in
  `rebar.config` with a one-line reason.
- Keep the facade thin: signing, encoding, XML, request building and response
  decoding belong in their modules.
- Path-style addressing stays the default; it works with every store.
- Do not add `livery_client:timeout/1` to the default stack: it breaks streamed
  downloads.
- Commit messages: one imperative subject line, and a body only when the
  reason is not obvious.
- Do not use the em-dash character in code, docs or messages.
