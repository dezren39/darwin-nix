# Retrieval rerun — pre-registered protocol (2026-12-14)

This protocol is fixed before scoring the new query sets. The earlier ten-query
pilot is exploratory and is not used to select a method or tune this rerun.
No model judges relevance. All source text and embeddings remain local.

## Order and resource gate

Now: derive and freeze the query/gold/candidate manifests, then run BM25 only.
After the Lead explicitly says the heavy deploy build has finished: run Arctic,
all blended settings and statistical summaries. Only afterwards run the
separately authorized OpenCode node_modules fixed-output hash build. No new
package installations; reuse the existing model snapshot GC root and dependencies.

## Source window and immutable sets

- Session evidence window: 90 days ending **2026-12-14T16:35:30Z**, the user's
  request for a larger rerun. Inspect all eligible records, not a transcript sample.
- Exclude this lane's session (`ses_e5d8b512d2dffemDo4K8VqGVSR`), generated
  benchmark/eval/result artifacts, and the ten pilot query strings.
- Target **200 unique queries per corpus** (tools/skills and documents/JSON/code),
  at least 100 per corpus and 20 distinct sessions per corpus. If evidence cannot
  meet a minimum under these rules, report the shortfall; do not fabricate cases
  or relax rules after seeing scores.
- Deduplicate normalized whitespace/case within a corpus and repository scope.
  Drop a normalized query with conflicting observed gold labels. Select at most
  200 eligible cases by ascending SHA256 of `20261214|corpus|scope|query|gold`.
- Freeze exact query/gold/candidate data, SHA256 fingerprints and exclusions
  **before any scoring**. Raw transcripts, query strings and code snapshots go
  only in the ignored local `.retrieval-rerun/`; publish aggregate counts,
  fingerprints, rules and metrics, not potentially private source snippets.

## Independent gold and ambiguity rules

### Tools/skills

1. Prefer actual Code Mode `state.metadata.toolCalls` records: they contain the
   executed `search` input, tool ID and completed/error status. Require a string
   query and completed search. This avoids guessing from source-code references.
   If metadata is missing, only a parsed literal search plus a single straight-line
   tool call is eligible; never execute transcript code.
2. Gold is the next completed, unambiguous actual tool invocation, either after
   the search in that metadata sequence or the next tool part in the same session,
   before another search, a user message, editing or unrelated work. Require one
   actual non-helper tool and no returned error; drop multiple possible next tools.
   Revision before freezing/scoring: an own-session schema inspection confirmed
   actual `tool`, `status` and `input` metadata exists, so it takes precedence over
   AST inference. No ranking results were inspected to make this choice.
3. A skill case uses the recorded user task followed by the first successful skill
   load before any other tool in that turn. Gold is the loaded skill ID, not a
   model's relevance judgment. Drop explicit `/skill` answer directives,
   background-result/system-update messages, tasks over 1600 characters and
   unavailable current skill IDs.
4. Reject empty queries, queries over 1600 characters, secret-bearing assignments,
   bearer/API-token patterns and cases without an eligible gold candidate.
5. Tool queries search tool candidates (with an actual recorded namespace filter
   when present); skill task queries search skill candidates. Report these source
   subsets as well as the combined corpus so the source-kind scope cannot hide
   opposite effects. Code Mode parameter names are parsed from captured signatures;
   MCP parameter names come from their input schemas.

### Documents/JSON/code

1. A query is a recorded literal grep/glob query followed immediately by a
   successful read of one file, with no intervening search/edit/user change.
   Gold is that actual file. Drop directory reads and multi-file ambiguity.
2. Restrict to literal text/name queries: reject regular-expression or glob
   operator queries, empty queries, and queries over 300 characters. This tests
   semantic retrieval against comparable lexical input, not regex execution.
3. Scope to the session's repository; identify a repository by a hash of its Git
   common directory, not a remote URL containing possible credentials.
4. Candidate files are the most frequently read eligible files in the evidence
   window, independent of query relevance: at least two successful reads,
   ordered by descending read count then canonical file ID. Maximum 1000 files,
   128 KiB per file and 32 MiB total snapshot text. Use current existing files,
   freeze their content hashes and report that historical reads may predate them.
5. Exclude temporary paths, Nix-store artifacts, auth/service credential files,
   environment/secret/key files, binary files and benchmark/result artifacts.
   Allowed text suffixes: md, txt, json/jsonc, ts/tsx, js/mjs, go, py, nix,
   yaml/yml, sh, toml and sql. Scan snapshots for secret-bearing content before
   retaining them. Require at least 20 candidates in a repository's search scope.
6. Drop a case whose gold is outside the pre-selected candidate pool.
7. **Pre-score amendment after eligibility audit, not after ranking:** the strict
   grep→read stratum yielded only 67 unique eligible cases. Add a separately
   labeled user-task→first-read stratum: require a real user task of 3–1600
   characters, no background/system message, and the first tool of the turn is
   one successful eligible file read. Its actual file is the gold. Keep the
   strict stratum and report both subsets; apply the same duplicate/conflict,
   candidate, privacy and session rules. Do not treat either kind as a manually
   written natural-language question. This amendment was recorded before any
   BM25 or Arctic scores were run.
8. **Lead-approved pre-score amendment after the second eligibility audit:**
   retain unchanged regex/glob-operator queries as a separate `grep-operators`
   or `glob-operators` stratum. Do not execute or paraphrase their operators in
   either retrieval method; report that these are lexical search expressions,
   not natural-language questions. Literal grep/glob cases remain separately
   labeled. Add `task-after-setup-read`: the first successful eligible read of a
   user turn may follow only tools in this fixed list: **skill, glob, grep,
   mcpx_discover**. Any other preceding tool, including shell, execute, messaging,
   write/edit or a failed setup tool, disqualifies this task stratum. A read
   consumes the task opportunity even when its file is ineligible. Keep direct
   `task-first-read` cases distinct. Gold is the actual single read file.
9. Report every source stratum separately and pooled. The Lead approved proceeding
   if documents remain below 100 after these additions: show actual sample/session
   counts and wider confidence intervals, never duplicate or invent queries.
   The 100-case and 20-session gates remain mandatory for tools/skills; document
   scoring requires nonempty evidence, with any coverage shortfall explicit.

## Methods fixed before results

- **BM25:** the Code Mode field-weighted algorithm (k1=1.2, b=0.75; name=3,
  namespace=2, description/body=1, namespace description=0.4, parameter names=0.3;
  the existing plural/camel/prefix and brevity behavior). No exact-path shortcut
  or learned relevance adjustment. Skills use ID/description; files use
  path/repository/body. Only positive lexical matches rank in BM25-only output.
- **Arctic:** official pinned Snowflake Arctic Embed m-v2.0, full 768 dimensions,
  query prefix `query: `, normalized cosine. Same candidate text as BM25 fields.
  Long candidate text is retained in bounded chunks; file/tool rank is the maximum
  chunk score, with deterministic canonical-ID tie breaking. No truncation or
  external embedding provider.
- **Score blends:** Arctic weights **0.1, 0.25, 0.5, 0.75, 0.9**. Independently
  min-max normalize each query's BM25 and Arctic scores over eligible candidates;
  zero lexical scores remain zero. Blend `w*Arctic + (1-w)*BM25`.
- **RRF:** equal reciprocal-rank fusion with k=60. Report it separately from
  score blending. Report every configuration, including BM25 and Arctic alone.

## Metrics, uncertainty and verdict

- Per corpus and setting: hit@1, hit@3, hit@10 and full-ranking mean reciprocal
  rank. An absent gold rank contributes zero; never drop failed queries after
  scoring. Publish failures separately.
- 95% percentile bootstrap intervals: 2000 **session-cluster** resamples,
  seed 20261214. Use identical resamples for paired differences against BM25
  and Arctic. Report all intervals, not just the best setting.
- Practical threshold fixed here: improvement of at least 0.02 in hit@3 or MRR
  and a paired 95% interval excluding zero. Otherwise call it indistinguishable
  from noise and prefer the simpler/cheaper method.
- Report index/snapshot preparation separately from steady query latency.
  Warm scoring: median and p95 across ten deterministic repeats. Arctic latency
  includes uncached query inference as well as ranking; do not substitute cached
  query-vector latency. Report batch inference separately.
- Memory: independent OS `ps` RSS, parent plus any live model child; distinguish
  resident loaded memory, scoring/index memory and post-idle memory. No model
  process starts during the current heavy-deploy gate.
- Plain verdict per corpus: use BM25, Arctic or a named blend/RRF, or no supported
  winner. State effect size, uncertainty, corpus coverage and resource cost.
