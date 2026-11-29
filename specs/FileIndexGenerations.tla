---- MODULE FileIndexGenerations ----
\* Generation order in core/src/file_index.zig. Two producers publish into
\* the one `ready` slot: a full scan (`buildOnce`, on the rebuild thread) and
\* the updater (`update`, on the FSEvents queue), which publishes its delta
\* and, past the overlay limit, a compacted base. A generation takes its
\* number when its content begins: a scan before it walks, a compaction
\* before it folds. The updater learns of a finished scan only through the
\* inbox, so it can publish a delta over an older base after the scan
\* published. `adopt` drops a generation older than the one it holds.
EXTENDS Naturals

CONSTANTS MaxGen,
          GuardAdopt  \* FALSE models an adopt that takes whatever is in the slot

VARIABLES nextGen, scanning, slot, inbox, updGen, cur, regressed
vars == <<nextGen, scanning, slot, inbox, updGen, cur, regressed>>

\* 0 means empty for scanning, slot and inbox.
Init == /\ nextGen = 0 /\ scanning = 0 /\ slot = 0 /\ inbox = 0
        /\ updGen = 0 /\ cur = 0 /\ regressed = FALSE

ScanStart == /\ scanning = 0 /\ nextGen < MaxGen
             /\ nextGen' = nextGen + 1 /\ scanning' = nextGen + 1
             /\ UNCHANGED <<slot, inbox, updGen, cur, regressed>>

\* publish(next) then handBase(fd, gen).
ScanFinish == /\ scanning # 0
              /\ slot' = scanning /\ inbox' = scanning /\ scanning' = 0
              /\ UNCHANGED <<nextGen, updGen, cur, regressed>>

\* takeBase: a base no newer than the updater's own is dropped.
UpdTake == /\ inbox # 0
           /\ updGen' = IF inbox > updGen THEN inbox ELSE updGen
           /\ inbox' = 0
           /\ UNCHANGED <<nextGen, scanning, slot, cur, regressed>>

\* publishWork, with or without having looked at the inbox first.
UpdPublish == /\ slot' = updGen
              /\ UNCHANGED <<nextGen, scanning, inbox, updGen, cur, regressed>>

\* compact runs only while no scan is in flight (`!fi.busy()`).
Compact == /\ scanning = 0 /\ nextGen < MaxGen
           /\ nextGen' = nextGen + 1 /\ updGen' = nextGen + 1 /\ slot' = nextGen + 1
           /\ UNCHANGED <<scanning, inbox, cur, regressed>>

Adopt == /\ slot # 0
         /\ IF GuardAdopt /\ slot < cur
              THEN UNCHANGED <<cur, regressed>>
              ELSE /\ cur' = slot
                   /\ regressed' = (regressed \/ slot < cur)
         /\ slot' = 0
         /\ UNCHANGED <<nextGen, scanning, inbox, updGen>>

Next == ScanStart \/ ScanFinish \/ UpdTake \/ UpdPublish \/ Compact \/ Adopt
Spec == Init /\ [][Next]_vars

TypeOK == /\ nextGen \in 0..MaxGen /\ cur \in 0..MaxGen /\ slot \in 0..MaxGen
          /\ updGen \in 0..MaxGen /\ regressed \in BOOLEAN

\* The query thread never goes back to an older generation once it held a
\* newer one, so it never unmaps a base for one a newer scan replaced.
NeverRegresses == ~regressed
====
