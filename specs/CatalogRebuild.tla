---- MODULE CatalogRebuild ----
\* Catalog.rebuildIndex (main thread) and Catalog.runRebuild (rebuild thread)
\* in app/src/search.zig. scan_pending, scan_thread_alive and the thread's
\* position form the state machine. FileIndex.rebuild has one caller here,
\* so one scan is one atomic step.
EXTENDS Naturals

CONSTANTS MaxCycles,   \* 0 models the code; N > 0 models an outer loop capped at N turns
          MaxRequests  \* how many times main calls rebuildIndex

VARIABLES pending,   \* scan_pending
          alive,     \* scan_thread_alive
          main,      \* main thread position inside rebuildIndex
          thr,       \* rebuild thread position
          cycles,
          requests,  \* rebuildIndex calls so far
          scans      \* FileIndex.rebuild calls so far

vars == <<pending, alive, main, thr, cycles, requests, scans>>

Init == /\ pending = FALSE /\ alive = FALSE
        /\ main = "idle" /\ thr = "none"
        /\ cycles = 0 /\ requests = 0 /\ scans = 0

\* rebuildIndex: scan_pending.store(true)
MainRequest == /\ main = "idle" /\ requests < MaxRequests
               /\ pending' = TRUE /\ requests' = requests + 1
               /\ main' = "cas"
               /\ UNCHANGED <<alive, thr, cycles, scans>>

\* rebuildIndex: scan_thread_alive.cmpxchgStrong(false, true)
MainCas == /\ main = "cas"
           /\ IF alive THEN main' = "idle" /\ alive' = alive
                       ELSE main' = "join" /\ alive' = TRUE
           /\ UNCHANGED <<pending, thr, cycles, requests, scans>>

\* rebuildIndex: th.join() on the old thread, then Thread.spawn(runRebuild)
MainSpawn == /\ main = "join" /\ thr \in {"none", "exited"}
             /\ thr' = "inner" /\ cycles' = 0 /\ main' = "idle"
             /\ UNCHANGED <<pending, alive, requests, scans>>

\* runRebuild inner loop: while (scan_pending.swap(false)) fi.rebuild(...)
ThrInner == /\ thr = "inner"
            /\ IF pending
                 THEN pending' = FALSE /\ scans' = scans + 1 /\ thr' = "inner"
                 ELSE thr' = "clear" /\ UNCHANGED <<pending, scans>>
            /\ UNCHANGED <<alive, main, cycles, requests>>

\* runRebuild: scan_thread_alive.store(false)
ThrClear == /\ thr = "clear" /\ alive' = FALSE /\ thr' = "check"
            /\ UNCHANGED <<pending, main, cycles, requests, scans>>

\* runRebuild: if (!scan_pending.load()) break
ThrCheck == /\ thr = "check"
            /\ thr' = IF pending THEN "claim" ELSE "exit"
            /\ UNCHANGED <<pending, alive, main, cycles, requests, scans>>

\* runRebuild: if (cmpxchg(false, true) != null) break, then the next outer turn
ThrClaim == /\ thr = "claim"
            /\ IF alive
                 THEN thr' = "exit" /\ UNCHANGED <<alive, cycles>>
                 ELSE /\ alive' = TRUE /\ cycles' = cycles + 1
                      /\ thr' = IF MaxCycles = 0 \/ cycles + 1 < MaxCycles THEN "inner" ELSE "exit"
            /\ UNCHANGED <<pending, main, requests, scans>>

\* runRebuild: cat.wake.wake(...) and return
ThrExit == /\ thr = "exit" /\ thr' = "exited"
           /\ UNCHANGED <<pending, alive, main, cycles, requests, scans>>

Next == MainRequest \/ MainCas \/ MainSpawn
        \/ ThrInner \/ ThrClear \/ ThrCheck \/ ThrClaim \/ ThrExit

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

TypeOK == /\ pending \in BOOLEAN /\ alive \in BOOLEAN
          /\ main \in {"idle", "cas", "join"}
          /\ thr \in {"none", "inner", "clear", "check", "claim", "exit", "exited"}

\* Once main is idle and no rebuild thread runs, every request was scanned and
\* the next rebuildIndex can spawn a thread. A stuck alive flag keeps
\* indexing() true and stops every later rebuild.
Quiet == main = "idle" /\ thr \in {"none", "exited"}
NoStrandedRebuild == Quiet => (~pending /\ ~alive)

EventuallySettles == <>[](~pending /\ ~alive)
====
