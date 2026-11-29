---- MODULE SearchAdopt ----
\* Catalog.query / poll (main thread), FileSearcher.run / adviseChunk (search
\* worker), and the rebuild thread landing an index in FileIndex.ready.
\* Code: Catalog and FileSearcher in app/src/search.zig, FileIndex in core/src/file_index.zig.
\* Each index generation is a number; adopt unmaps the old one.
EXTENDS Naturals, FiniteSets

CONSTANTS MaxQueries, MaxLands, MaxHints, HintChunks,
          GuardAdopt  \* FALSE is a mutation: adopt without checking taken.active

VARIABLES cur, ready, unmapped, nextGen,
          reqSeq, reqGen, servedSeq, pendingSeq,
          busy, wpc, wGen, wSeq, hasResult, resSeq, resGen,
          hint, hintLeft,
          wake, owedWake, badMainRead,
          queries, lands, hints

vars == <<cur, ready, unmapped, nextGen, reqSeq, reqGen, servedSeq, pendingSeq,
          busy, wpc, wGen, wSeq, hasResult, resSeq, resGen, hint, hintLeft,
          wake, owedWake, badMainRead, queries, lands, hints>>

Init == /\ cur = 1 /\ ready = 0 /\ unmapped = {} /\ nextGen = 2
        /\ reqSeq = 0 /\ reqGen = 0 /\ servedSeq = 0 /\ pendingSeq = 0
        /\ busy = FALSE /\ wpc = "wait" /\ wGen = 0 /\ wSeq = 0
        /\ hasResult = FALSE /\ resSeq = 0 /\ resGen = 0
        /\ hint = 0 /\ hintLeft = 0
        /\ wake = FALSE /\ owedWake = FALSE /\ badMainRead = FALSE
        /\ queries = 0 /\ lands = 0 /\ hints = 0

\* Catalog.query with a worker: searcher.submit(seq, current view, text)
Query == /\ queries < MaxQueries
         /\ reqSeq' = reqSeq + 1 /\ reqGen' = cur /\ pendingSeq' = reqSeq + 1
         /\ queries' = queries + 1
         /\ UNCHANGED <<cur, ready, unmapped, nextGen, servedSeq, busy, wpc, wGen, wSeq,
                        hasResult, resSeq, resGen, hint, hintLeft, wake, owedWake, badMainRead, lands, hints>>

\* Catalog.prefetchIndex: searcher.requestHint(current mapping)
Prefetch == /\ hints < MaxHints
            /\ hint' = cur /\ hintLeft' = HintChunks /\ hints' = hints + 1
            /\ UNCHANGED <<cur, ready, unmapped, nextGen, reqSeq, reqGen, servedSeq, pendingSeq,
                           busy, wpc, wGen, wSeq, hasResult, resSeq, resGen, wake, owedWake, badMainRead, queries, lands>>

\* searchLanded -> Catalog.poll: takeResult, then adopt when the worker is not active.
\* Both run on the main thread; only the main thread can make the worker active again.
Poll == /\ wake
        /\ LET active == busy \/ reqSeq > servedSeq \/ hint /= 0
               adopt  == ready /= 0 /\ (~active \/ ~GuardAdopt)
               merge  == ~adopt /\ hasResult /\ pendingSeq /= 0 /\ resSeq = pendingSeq
           IN /\ wake' = FALSE /\ hasResult' = FALSE
              /\ IF adopt
                   THEN /\ unmapped' = unmapped \cup {cur} /\ cur' = ready /\ ready' = 0
                        /\ pendingSeq' = 0 /\ UNCHANGED badMainRead
                   ELSE /\ UNCHANGED <<unmapped, cur, ready>>
                        \* rank(live.arena, ..., &res.view, ...) reads the result's mapping
                        /\ badMainRead' = (badMainRead \/ (merge /\ resGen \in unmapped))
                        /\ pendingSeq' = IF merge THEN 0 ELSE pendingSeq
        /\ UNCHANGED <<nextGen, reqSeq, reqGen, servedSeq, busy, wpc, wGen, wSeq, resSeq, resGen,
                       hint, hintLeft, owedWake, queries, lands, hints>>

\* Rebuild thread: buildOnce swaps the new mapping into ready (unmapping a stale one)
Land == /\ lands < MaxLands
        /\ ready' = nextGen /\ nextGen' = nextGen + 1 /\ lands' = lands + 1
        /\ unmapped' = IF ready /= 0 THEN unmapped \cup {ready} ELSE unmapped
        /\ owedWake' = TRUE
        /\ UNCHANGED <<cur, reqSeq, reqGen, servedSeq, pendingSeq, busy, wpc, wGen, wSeq,
                       hasResult, resSeq, resGen, hint, hintLeft, wake, badMainRead, queries, hints>>

\* runRebuild: cat.wake.wake(...) before returning
LandWake == /\ owedWake /\ owedWake' = FALSE /\ wake' = TRUE
            /\ UNCHANGED <<cur, ready, unmapped, nextGen, reqSeq, reqGen, servedSeq, pendingSeq,
                           busy, wpc, wGen, wSeq, hasResult, resSeq, resGen, hint, hintLeft,
                           badMainRead, queries, lands, hints>>

\* FileSearcher.run take block: newest query first, else the next hint chunk
Take == /\ wpc = "wait" /\ (reqSeq > servedSeq \/ hint /= 0)
        /\ busy' = TRUE
        /\ IF reqSeq > servedSeq
             THEN /\ servedSeq' = reqSeq /\ wSeq' = reqSeq /\ wGen' = reqGen /\ wpc' = "search"
                  /\ UNCHANGED hintLeft
             ELSE /\ wGen' = hint /\ hintLeft' = hintLeft - 1 /\ wpc' = "advise"
                  /\ UNCHANGED <<servedSeq, wSeq>>
        /\ UNCHANGED <<cur, ready, unmapped, nextGen, reqSeq, reqGen, pendingSeq,
                       hasResult, resSeq, resGen, hint, wake, owedWake, badMainRead, queries, lands, hints>>

\* search_fn finished; post the result under the mutex
Post == /\ wpc = "search"
        /\ hasResult' = TRUE /\ resSeq' = wSeq /\ resGen' = wGen /\ busy' = FALSE /\ wpc' = "ready"
        /\ UNCHANGED <<cur, ready, unmapped, nextGen, reqSeq, reqGen, servedSeq, pendingSeq,
                       wGen, wSeq, hint, hintLeft, wake, owedWake, badMainRead, queries, lands, hints>>

\* adviseChunk: busy = false; when the hint is used up, clear it and wake
Advised == /\ wpc = "advise" /\ busy' = FALSE
           /\ IF hint /= 0 /\ hintLeft = 0
                THEN hint' = 0 /\ wpc' = "ready"
                ELSE UNCHANGED hint /\ wpc' = "wait"
           /\ UNCHANGED <<cur, ready, unmapped, nextGen, reqSeq, reqGen, servedSeq, pendingSeq,
                          wGen, wSeq, hasResult, resSeq, resGen, hintLeft, wake, owedWake, badMainRead,
                          queries, lands, hints>>

\* ready_fn -> searchWake
WorkerWake == /\ wpc = "ready" /\ wake' = TRUE /\ wpc' = "wait"
              /\ UNCHANGED <<cur, ready, unmapped, nextGen, reqSeq, reqGen, servedSeq, pendingSeq,
                             busy, wGen, wSeq, hasResult, resSeq, resGen, hint, hintLeft, owedWake,
                             badMainRead, queries, lands, hints>>

Next == Query \/ Prefetch \/ Poll \/ Land \/ LandWake \/ Take \/ Post \/ Advised \/ WorkerWake

Spec == Init /\ [][Next]_vars
        /\ WF_vars(Poll) /\ WF_vars(LandWake) /\ WF_vars(Take)
        /\ WF_vars(Post) /\ WF_vars(Advised) /\ WF_vars(WorkerWake)

TypeOK == cur \in Nat /\ ready \in Nat /\ wpc \in {"wait", "search", "advise", "ready"}

\* No thread reads a mapping after adopt or buildOnce unmapped it.
WorkerReadsMapped == wpc \in {"search", "advise"} => wGen \notin unmapped
MainReadsMapped == ~badMainRead
CurrentMapped == cur \notin unmapped

\* A landed index is adopted once typing stops: no stale results forever.
LandedGetsAdopted == <>[](ready = 0)
====
