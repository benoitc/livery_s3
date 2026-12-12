# livery_s3 documentation and maintainability plan

Review of `main` at b262216 (after 0.3.4, with #9 and #10 merged), made
on 2026-11-29 before 0.3.5. It is the first review of livery_s3; the next
one updates this file. Nothing in `src/` or `test/` was changed.

## Update of 2026-12-12, before 0.3.6

Review of `main` at 1060d21. Since 0.3.5, only the dependencies changed:
livery is pinned to 0.16.x (`~> 0.16.0`), and hackney is no longer a direct
dependency. livery requires and starts hackney, and livery_s3 never calls it
directly; it only selects livery's hackney adapter and passes hackney options
through it. Our own pin had to be raised in lockstep every time livery moved
hackney's minor version.

Re-measured: every module has the size given in "Fixed in 0.3.5" and
section 9 (`livery_s3` 1,025 lines and 48 exports, `livery_s3_request` 360,
`livery_s3_response` 439, the others unchanged). No pull request is open. The
docs name no dependency version, so none went stale.

New findings, none blocking:

- `docs/how-it-works.md` ends the layer diagram with "transport (hackney)".
  Now that hackney is not a dependency of livery_s3, say where it comes
  from: livery's `livery_client_hackney` adapter, which you replace with the
  `adapter` option. Primary problem: documentation.
- The `timeout` option is described as hackney `recv_timeout` in
  `livery_s3:new/1`, `docs/features.md` and `AGENTS.md`. That stays true
  only with the default adapter; a custom `adapter` may ignore it. Worth one
  sentence where the option is documented. Primary problem: documentation.

Still open from the first review: `livery_s3_sigv4:presigned_url/8` keeps its
eight parameters (section 10), as decided for 0.3.5.

Recommendation for 0.3.6: nothing blocks the release. Both findings are a
sentence each and can go in with it or later.

Fixed in 0.3.6, as the maintainer asked: the diagram in
`docs/how-it-works.md` ends with the adapter, and a paragraph below it says
where hackney comes from and how to tune or replace it. The `new/1` doc,
`docs/features.md` and `AGENTS.md` say the default hackney adapter applies
`timeout` as `recv_timeout`; `new/1` shows `adapter_opts => #{hackney => ...}`.

## Fixed in 0.3.5

The maintainer asked for every finding to be fixed before the release. The
sections below are the review as it was made; this section says what
changed, so the next review starts from here.

- Finding 1: the `new/1` doc, `docs/features.md`, `AGENTS.md` and the
  `livery_s3_redirect` doc give the real order, and say that a custom
  `stack` replaces the redirect layer and how to add it back.
  `stack_order_test` pins the order.
- Finding 2: `AGENTS.md` is corrected and now points to `CONTRIBUTING.md`
  (new) for the code and test maps instead of keeping its own.
- Finding 3: `docs/how-it-works.md` (new).
- Finding 4: every module is in a sidebar group; `livery_s3_credentials` and
  `livery_s3_checksum` are in "Public API".
- Finding 5: the open `TODO.md` items are in `docs/features.md` "Not in
  scope (yet)"; `TODO.md` is removed.
- Finding 6: request construction moved to `livery_s3_request` (360 lines,
  22 exported) and response decoding to `livery_s3_response` (439 lines,
  22 exported). `livery_s3` went from 1,652 lines and 128 functions to
  1,025 lines and 65 functions; its 48 exports are unchanged.
- Smaller points: the suite is now `livery_s3_integration_SUITE`, with a
  module doc for both stores; the `livery_s3_sigv4` wording is fixed;
  `docs/features.md` points to `new/1` for the options; the README ends with
  "Where to go next"; `livery_s3_docs_tests` (new) checks that every Erlang
  block in the docs parses and calls exported functions.

How the questions in section 13 were settled:

1. Request construction and response decoding left the facade (finding 6).
2. A custom `stack` still replaces redirects; that is now documented, so you
   keep full control of the stack.
3. `TODO.md` folded into `docs/features.md` and removed.
4. The suite is renamed `livery_s3_integration_SUITE`.
5. `livery_s3_credentials` and `livery_s3_checksum` joined "Public API".
6. PR #3 closed as superseded by 3d2b07a.
7. The doc code blocks are checked, at parse and export level; they are not
   run, since they need a live store.

Not changed: `livery_s3_sigv4:presigned_url/8` keeps its eight parameters
(section 10). It is exported, and changing its signature in a patch release
could break a caller.

## What it found

livery_s3 is in good shape for a user. The README orients you, and
`docs/features.md` covers all 48 exported functions of `livery_s3`, each with an
example (checked: every function the README and `docs/features.md` call
exists). Every module has a module doc that says why it exists, not only
what it does. Functions are short: the longest in the project is 47 lines.

The gaps are in accuracy in one place, and on the contributor side:

1. **The layer order is wrong in four places.** The `new/1` doc,
   `docs/features.md` ("Resilience") and `AGENTS.md` give the stack as
   `[concurrency, circuit_breaker, retry, balance, signing]`. The code
   (`build_stack/2`, `src/livery_s3.erl:219`) builds
   `[concurrency?, circuit_breaker?, redirect, retry, balance?, signing]`.
   The `livery_s3_redirect` doc says it sits "above the retry layer and
   below signing", which reads as a contradiction. Nothing says that a
   custom `stack` also drops redirect following, so a user who passes one
   silently loses it. No test pins the order (`stack_builders_test` only
   checks that each variant builds).
2. **The only map of the code is `AGENTS.md`, written for agents, and it is
   stale.** It says `livery` is a git dep (it is Hex `~> 0.15`), its layout
   leaves out `livery_s3_checksum` and `livery_s3_sse`, and it describes the
   integration suite as Garage only (it also runs against RustFS, locally and
   in CI). There is no `CONTRIBUTING.md`, so a person has no page that says
   where to change a behaviour or which test covers it.
3. **No page explains how the client works.** The request flow, why one
   module owns URL encoding, the error model and how credentials are resolved
   per request are spread over `AGENTS.md` and seven module docs. A user
   debugging a signature mismatch or a contributor adding an operation has to
   assemble them.
4. **The reference sidebar hides 5 of the 11 modules.** The ex_doc groups list
   `livery_s3` and five "Internals". `livery_s3_credentials` is not grouped,
   though `new/1` sends you there for the provider types, and neither are
   `livery_s3_redirect`, `livery_s3_credentials_store`, `livery_s3_app` and
   `livery_s3_sup`. `livery_s3_checksum` is labelled internal, but its
   `compute/2` is documented for you to verify a download.
5. **The roadmap lives in two places.** `TODO.md` (57 lines) lists 14 open
   items; `docs/features.md` "Not in scope (yet)" lists 4. Its 17 done items
   repeat what `docs/features.md` already documents.
6. **`livery_s3.erl` holds the operations and most of their plumbing.** It is
   1,652 lines (1,417 of code), 128 functions, 48 exported, four times the next
   module. It reads well locally (longest function 30 lines), but 686 lines,
   42% of it, are request construction, XML body building and response
   decoding, not operations. `AGENTS.md` asks to keep the facade thin.

Smaller points: `livery_s3_garage_SUITE` runs against both stores but its
name and module doc say Garage; the `livery_s3_sigv4` doc says "Used two
ways" and lists three; `docs/features.md` sends you to "the Overview for
construction and options", but the full option list is in the `new/1` doc;
open PR #3 (LICENSE in ex_doc) is superseded by 3d2b07a; the code blocks in
the docs are not compiled or run by any suite.

## Recommendation for 0.3.5

0.3.5 carries only dependency changes (livery 0.15, hackney 4.12.4, erlfmt
and rebar3_lint). Nothing here blocks it.

Worth fixing first, because a user can be misled today and the fix is
documentation only: finding 1 (layer order, and what a custom `stack`
drops). Everything else can wait.

## 1. Recommended documentation structure

Read in this order:

1. **Orientation: `README.md`** (ex_doc "Overview"). What livery_s3 is, who it
   is for, a first request, where to go next.
2. **Concepts and architecture: `docs/how-it-works.md`** (new). The client,
   its layer stack, a request's path, signing, errors, credentials,
   addressing, streaming.
3. **Reference: `docs/features.md`.** Every capability and the function
   behind it, with examples.
4. **Developer guide and workflows: `CONTRIBUTING.md`** (new). The code map,
   the test map, checks, and "If you want to..." guides.
5. **History: `CHANGELOG.md`.**

`AGENTS.md` keeps the rules agents need and links to `CONTRIBUTING.md` for the
map, so the two cannot drift apart again.

## 2. Starting point

`README.md`. It already works as one. Add a short "Where to go next" section
at the end: `docs/features.md` to find an operation, `docs/how-it-works.md`
to understand or debug the client, `CONTRIBUTING.md` to change it.

## 3. Audience and purpose of each document

| Document | Reader | Purpose |
|---|---|---|
| `README.md` | Anyone arriving | Decide whether it fits, make a first call |
| `docs/how-it-works.md` | Users debugging, contributors | Mental model of the client |
| `docs/features.md` | Users | Find the function and options for a task |
| `CONTRIBUTING.md` | Contributors | Know where to change what, and how to check it |
| `CHANGELOG.md` | Users upgrading | What changed and what it means for you |
| `AGENTS.md` | Coding agents | Rules and checks, links to `CONTRIBUTING.md` |
| Module docs | Users and contributors | Contract of each module |

## 4. Existing documents

| Document | Decision | Reason |
|---|---|---|
| `README.md` (176 lines) | Keep | Clear orientation. Add "Where to go next". |
| `docs/features.md` (590 lines) | Keep, edit | Good capability reference. Fix the layer order, link `new/1` for options, take the open roadmap items from `TODO.md`. |
| `CHANGELOG.md` | Keep | Follows the project rules. |
| `AGENTS.md` (146 lines) | Rewrite parts | Fix the stale facts (finding 2). Move the code map to `CONTRIBUTING.md` and link it. |
| `CLAUDE.md` | Keep | Includes `AGENTS.md`. |
| `TODO.md` | Merge, then remove | Open items go to `docs/features.md`; done items are already documented there (question 3). |
| `livery_s3` `new/1` doc | Edit | Real layer order; say that a custom `stack` replaces redirect too. |
| `livery_s3_redirect` module doc | Edit | State its position plainly: outside retry, so one redirect is followed per logical request, not per retry. |
| `livery_s3_sigv4` module doc | Edit | "two ways" lists three. |
| `livery_s3_garage_SUITE` module doc | Rewrite | It runs against Garage and RustFS, selected by `LIVERY_S3_BACKEND`. |

## 5. Missing documents

**`docs/how-it-works.md`**

- Intent: give the mental model before the details.
- Reader: a user debugging a failing request, a contributor before a first
  change.
- After reading, you know what a client value holds, which layers a request
  goes through and in what order, which module owns encoding and signing,
  where each error comes from, and when credentials are fetched.
- Points next to: `CONTRIBUTING.md` to change it, `docs/features.md` for
  options.
- Detail: one page, about 150 lines, one diagram, no function lists.

**`CONTRIBUTING.md`**

- Intent: let a contributor change one behaviour without reading the whole
  repository.
- Reader: a first-time or occasional contributor.
- After reading, you can set up (including `_checkouts/livery`), find the
  module and test for a behaviour, run the right checks, and add an
  operation, an option, a provider or a store.
- Points next to: `docs/how-it-works.md`, the module docs, the tests.
- Detail: the navigation table from section 7, the guides from section 11,
  the checks from `AGENTS.md`.

## 6. Concepts that need a dedicated explanation

All belong in `docs/how-it-works.md`, one short section each:

- **The client and its layer stack.** One `livery_client` per client value;
  the real order; what each layer is for; which need the `livery` or
  `livery_s3` application started; what `stack` replaces.
- **One owner for URL encoding.** Operations build the URL with
  `livery_s3_uri`, and the signer reads the path and query back out of it, so
  the signed and sent forms cannot differ. This is the reason a contributor
  must never build a query string by hand.
- **The error model.** Where each `reason()` comes from: `not_found` on HEAD,
  the `{s3, Code, Message, Info}` tuple from an error body, `overloaded` and
  `circuit_open` from layers, and the conditional mappings
  (`precondition_failed`, `conditional_request_conflict`) that apply only
  when you pass a conditional option.
- **Credentials.** Fixed and dynamic handles, resolution on every request,
  the ETS cache and its refresh margin, why refreshing providers need the
  application started.
- **Addressing.** Why path style is the default, and why region redirects
  can only move the host under virtual-hosted addressing.
- **Streaming.** `{stream, Fun}` bodies, why they are never retried, why
  `content_length` is required for uploads, and why there is no timeout layer.
- **Store differences.** Features vary by store; a missing one returns
  `NotImplemented`; the suite's capability table records which store has what.

## 7. Navigation guide

| You want to understand | Module | Tests | Docs |
|---|---|---|---|
| Client options and the layer stack | `livery_s3` `new/1`, `build_stack/2` (`src/livery_s3.erl:161-289`) | `livery_s3_tests` "Resilience" (line 843), `livery_s3_account_tests` | `new/1` doc, `docs/features.md` "Resilience" |
| An object, bucket, versioning or multipart operation | `livery_s3`, section of the same name (sections start at lines 347, 514, 560, 670, 724, 947) | `livery_s3_tests` (same sections), `livery_s3_stream_upload_tests`, `livery_s3_tagging_tests`, the integration suite | `docs/features.md` |
| How a response becomes a result map | `livery_s3` "Response decoding" (line 1053) | `livery_s3_tests` | none yet |
| SigV4 signing, presigned URL and POST | `livery_s3_sigv4` | `livery_s3_sigv4_tests` (AWS worked examples), `livery_s3_post_tests` | `livery_s3_sigv4` doc |
| URL encoding and endpoints | `livery_s3_uri` | `livery_s3_uri_tests`, `livery_s3_encoding_tests` | `livery_s3_uri` doc |
| XML parsing | `livery_s3_xml` | `livery_s3_xml_tests` | `livery_s3_xml` doc |
| Region redirects | `livery_s3_redirect` | `livery_s3_tests` "Region redirects" (line 995) | `livery_s3_redirect` doc |
| Credentials and their refresh | `livery_s3_credentials`, `livery_s3_credentials_store`, `livery_s3_app`, `livery_s3_sup` | `livery_s3_credentials_tests`, `livery_s3_anonymous_tests` | `docs/features.md` "Credentials" |
| Checksums | `livery_s3_checksum` | `livery_s3_checksum_tests`, integration suite | `docs/features.md` "Integrity checksums" |
| Server-side encryption | `livery_s3_sse` | `livery_s3_sse_tests` | `docs/features.md` "Server-side encryption" |
| Offline request/response tests | `test/livery_s3_fake_adapter.erl`, `test/livery_s3_test_util.erl` | helpers at the end of `livery_s3_tests` (line 1171) | none yet |
| Real stores | `test/livery_s3_garage_SUITE.erl` (capability table at line 844), `test/docker/`, `Makefile`, `.github/workflows/ci.yml` | `make test`, `make test-rustfs` | `README.md` "Testing" |

## 8. Modules that need better documentation

- **`livery_s3`**: the module doc is right for users. Contributors need a
  section map (operations, then plumbing, request construction, response
  decoding, utilities) with the reason for the split. It belongs in
  `CONTRIBUTING.md`, not in the module doc.
- **`livery_s3_redirect`**: its position, and that a custom `stack` leaves it
  out (finding 1).
- **`livery_s3_credentials`**: well documented, but missing from the sidebar
  groups, so hard to reach from the reference (finding 4).
- **`livery_s3_garage_SUITE`**: the module doc and name (finding 2).

## 9. Size, complexity and responsibilities

| Module | Lines (code) | Functions | Exported | Longest function |
|---|---|---|---|---|
| `livery_s3` | 1,652 (1,417) | 128 | 48 | `parse_versions/1`, 30 lines |
| `livery_s3_sigv4` | 425 (359) | 28 | 6 | `presigned_url/8`, 47 lines |
| `livery_s3_credentials` | 396 (332) | 29 | 3 | `prepare/1`, 29 lines, 11 clauses |
| `livery_s3_uri` | 213 (167) | 17 | 7 | `split_host_port/1`, 18 lines |
| `livery_s3_checksum` | 145 (118) | 14 | 5 | `headers/2`, 14 lines |
| `livery_s3_sse` | 122 (102) | 9 | 4 | 17 lines |
| `livery_s3_redirect` | 108 (90) | 8 | 1 | `redirect/2`, 19 lines |
| `livery_s3_credentials_store` | 101 (78) | 9 | 6 | `handle_call/3`, 17 lines |
| `livery_s3_xml` | 94 (69) | 9 | 5 | 13 lines |
| `livery_s3_sup`, `livery_s3_app` | 22, 15 | 2 each | 2 each | |

Every module but `livery_s3` has one responsibility that its first paragraph
states.

**`livery_s3`**, primary problem: module organisation, documentation first.

| Section | Lines | Content |
|---|---|---|
| Construction | 107-346 (240) | `new/1`, credentials, stack builders (70 lines), presign wrappers |
| Operations | 347-966 (620) | objects, tagging, buckets, versioning, multipart (223), batch delete |
| Request plumbing | 967-1052 (86) | send, decode errors, check status |
| Response decoding | 1053-1315 (263) | headers and XML trees to result maps |
| Request construction | 1316-1607 (292) | headers, queries, XML request bodies |
| Utilities | 1608-1652 (45) | quoting, conversions, XML escaping |

- Why it is hard: to add or change one operation you scroll between three
  places (the operation, its request helpers, its decoder), about 600 lines
  apart.
- Boundaries visible: operations; request construction; response decoding.
  XML parsing already lives in `livery_s3_xml`, but XML building
  (`build_delete_xml`, `build_tagging_xml`, `build_complete_xml`,
  `create_bucket_body`, `xml_escape`) and decoding into result maps do not.
- Documentation first: yes. A section map in `CONTRIBUTING.md` removes most of
  the cost.
- Would a split help: probably, later. Moving request construction and
  response decoding to two modules (for example `livery_s3_request` and
  `livery_s3_response`) would leave about 860 lines of construction and
  operations, and keep the facade what `AGENTS.md` asks for. It would not
  change behaviour.
- Affected: `src/livery_s3.erl`, two new modules, the ex_doc groups. Tests
  go through the facade, so `livery_s3_tests` and the integration suite do
  not change; unit tests for the decoders could be added.
- Not before a release, and only after question 1.

## 10. Large functions worth a look

None is long. Two are worth reading when you are next in the area:

- `livery_s3_sigv4:presigned_url/8` (47 lines, 8 parameters). The arity
  comes from the clock being passed in for testability; a map of inputs, as
  `authorization/1` takes, would read better.
- `livery_s3_credentials:prepare/1` (29 lines, 11 clauses), one clause per
  provider. That is coherent; it is where a new provider goes.

## 11. "If you want to..." guides

For `CONTRIBUTING.md`. Each names the real files.

- **Add an S3 operation.** Add the export and the function in the matching
  section of `src/livery_s3.erl`; build the URL with `livery_s3_uri` (never by
  hand); parse XML with `livery_s3_xml`; decode in the "Response decoding"
  section. Test it offline in `test/livery_s3_tests.erl` with the fake adapter,
  then in `test/livery_s3_garage_SUITE.erl`, adding a capability if a store
  lacks it. Document it in `docs/features.md`.
- **Add a request option or header.** Request construction section of
  `src/livery_s3.erl` (`object_write_headers/1`, `conditional_headers/1`, ...).
  Headers named `x-amz-*` are signed automatically by `livery_s3_sigv4`.
- **Add a credential provider.** A clause in `livery_s3_credentials:prepare/1`
  (fixed or dynamic handle), tests in `test/livery_s3_credentials_tests.erl`,
  the `default` chain if it belongs there, `docs/features.md` "Credentials".
- **Add a store to the integration suite.** `test/docker/<store>-up.sh` and
  `-down.sh`, a `Makefile` target, a `capabilities/1` clause in the suite, a
  CI matrix entry in `.github/workflows/ci.yml`.
- **Debug a `SignatureDoesNotMatch`.** Compare the canonical request: the
  signer reads it from the URL built by `livery_s3_uri`. Reproduce it with
  `livery_s3_sigv4:authorization/1` and the vectors in
  `test/livery_s3_sigv4_tests.erl`.
- **Follow one request through the client.** Build a client with
  `adapter => livery_s3_fake_adapter` and `test_pid => self()`; the adapter
  sends you each request as signed. See the helpers at the end of
  `test/livery_s3_tests.erl`.
- **Change the retry or resilience defaults.** `?DEFAULT_RETRY` and the layer
  builders in `src/livery_s3.erl`; tests in the "Resilience" section of
  `livery_s3_tests`; the `new/1` doc and `docs/features.md` "Resilience".
- **Work on livery at the same time.** Symlink `_checkouts/livery` to your
  livery checkout; push and release livery before relying on it here.

## 12. Diagrams and examples

- `docs/how-it-works.md`: one diagram of the layer stack, outermost to
  innermost, marking which layers are optional and which need an
  application started.
- The same page: the path of one `put_object` call, from URL building to
  the signed request the transport sends.
- `CONTRIBUTING.md`: a worked example of adding a small operation (for
  example `get_bucket_location/2`, the shortest end to end).

## 13. Questions for the maintainer

1. "Keep the facade thin": does it mean signing, encoding and XML parsing
   only, or should request construction and response decoding also leave
   `livery_s3` (section 9)?
2. A custom `stack` drops region-redirect following. Is that intended (you
   own the whole stack), or should redirect be added like signing is?
3. Fold the open `TODO.md` items into `docs/features.md` and remove
   `TODO.md`?
4. Rename `livery_s3_garage_SUITE` now that it runs against two stores? The
   `Makefile`, CI and `README.md` refer to it.
5. Should `livery_s3_credentials` and `livery_s3_checksum` join the "Public
   API" group, since users configure and call them?
6. Close PR #3, superseded by 3d2b07a?
7. Do you want the doc code blocks checked by a suite, as livery does with
   `livery_docs_SUITE`?

## 14. Implementation order

1. Before 0.3.5, if you choose: the layer order in the `new/1` doc,
   `docs/features.md`, `AGENTS.md` and the `livery_s3_redirect` doc, and the
   custom `stack` note (question 2 decides the wording). A test pinning the
   order would keep it true.
2. Stale facts in `AGENTS.md`; the suite module doc; the `livery_s3_sigv4`
   wording.
3. ex_doc groups (question 5).
4. `CONTRIBUTING.md` with the navigation table and the guides.
5. `docs/how-it-works.md`.
6. `TODO.md` into `docs/features.md` (question 3).
7. The `livery_s3` organisation, once question 1 is answered.
8. A docs check, if question 7 says yes.
