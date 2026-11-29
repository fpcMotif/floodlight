---- MODULE FileIndexRebuild ----
\* FileIndex.rebuild in core/src/file_index.zig, called from several
\* threads at once (the "rebuilds from many threads" test does this with 8).
\* Doc contract: "Blocks the calling thread for a scan that begins after this
\* call. When a scan is already running, it returns at once and the running
\* caller scans once more."
EXTENDS Naturals, FiniteSets

CONSTANTS Callers,
          Cap  \* 0 models the code; N > 0 models a loop capped at N turns

VARIABLES running, requested, pc, iter, owed
\* owed[c]: c asked for a scan and no scan has begun since (requested.swap(0)
\* is where a scan begins, since it consumes every request so far).

vars == <<running, requested, pc, iter, owed>>

Init == /\ running = FALSE /\ requested = 0
        /\ pc = [c \in Callers |-> "start"] /\ iter = [c \in Callers |-> 0]
        /\ owed = [c \in Callers |-> FALSE]

Add(c) == /\ pc[c] = "start"   \* requested.fetchAdd(1)
          /\ requested' = requested + 1 /\ owed' = [owed EXCEPT ![c] = TRUE]
          /\ pc' = [pc EXCEPT ![c] = "cas"]
          /\ UNCHANGED <<running, iter>>

Cas(c) == /\ pc[c] = "cas"     \* running.cmpxchgStrong(false, true) != null -> break
          /\ IF running THEN pc' = [pc EXCEPT ![c] = "done"] /\ UNCHANGED running
                        ELSE pc' = [pc EXCEPT ![c] = "swap"] /\ running' = TRUE
          /\ UNCHANGED <<requested, iter, owed>>

Swap(c) == /\ pc[c] = "swap"   \* requested.swap(0); buildOnce() follows
           /\ requested' = 0 /\ owed' = [d \in Callers |-> FALSE]
           /\ pc' = [pc EXCEPT ![c] = "store"]
           /\ UNCHANGED <<running, iter>>

Store(c) == /\ pc[c] = "store" \* running.store(false); notify.ready(...)
            /\ running' = FALSE /\ pc' = [pc EXCEPT ![c] = "load"]
            /\ UNCHANGED <<requested, iter, owed>>

Load(c) == /\ pc[c] = "load"   \* if (requested.load() == 0) return; else next loop turn
           /\ IF requested = 0 \/ (Cap > 0 /\ iter[c] + 1 >= Cap)
                THEN pc' = [pc EXCEPT ![c] = "done"] /\ UNCHANGED iter
                ELSE /\ pc' = [pc EXCEPT ![c] = "cas"]
                     /\ iter' = [iter EXCEPT ![c] = iter[c] + 1]
           /\ UNCHANGED <<running, requested, owed>>

\* A finished caller may call rebuild again, as Catalog.runRebuild does.
Again(c) == /\ pc[c] = "done" /\ pc' = [pc EXCEPT ![c] = "start"] /\ iter' = [iter EXCEPT ![c] = 0]
            /\ UNCHANGED <<running, requested, owed>>

Next == \E c \in Callers : Add(c) \/ Cas(c) \/ Swap(c) \/ Store(c) \/ Load(c) \/ Again(c)
Spec == Init /\ [][Next]_vars

TypeOK == running \in BOOLEAN /\ requested \in Nat

\* When every caller has returned, no request is left without a scan that
\* began after it, and busy() reads false.
AllDone == \A c \in Callers : pc[c] = "done"
EveryRequestScanned == AllDone => (\A c \in Callers : ~owed[c]) /\ requested = 0 /\ ~running

\* State constraint: keeps the search finite when callers call again forever.
Bound == requested <= 3 /\ \A c \in Callers : iter[c] <= 4
====
