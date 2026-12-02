--------------------------- MODULE PoolOwnership ---------------------------
EXTENDS Integers, FiniteSets, Sequences

CONSTANTS FeatureCount, MaxAdmissions, MaxFeatureOccurrences, Capacities, Variant

Features == 1..FeatureCount
IDs == 1..MaxAdmissions
Sizes == 1..2
Candidates == [features : SUBSET Features, size : Sizes]
FeatureLists == UNION { [1..n -> Features] : n \in 0..MaxFeatureOccurrences }

ASSUME /\ FeatureCount > 0
       /\ MaxAdmissions > 0
       /\ MaxFeatureOccurrences > 0
       /\ Capacities # {}
       /\ Capacities \subseteq 1..MaxAdmissions
       /\ Variant \in {"current", "capacityFirst", "forgetClaims", "overcountDuplicates"}

VARIABLES capacity, entries, owners, counts, live, inserted, step
vars == <<capacity, entries, owners, counts, live, inserted, step>>

\* `entries` saves the size and feature set reported at each admission.
\* `counts` follows the Swift ledger's array of current claim counts.
\* `owners` maps a feature to an ID, or 0 if no input has claimed the feature.
\* `inserted` counts all pool insertions. `live` contains only drawable IDs.
\* Model IDs start at 1 so that 0 can also mean generation in a draw result.
\* `step` stores the current phase and the data needed for its checks.
Ready == [phase |-> "ready", priorLive |-> {}, losers |-> {},
          rejected |-> [features |-> {}, size |-> 1], draw |-> 0]

Init == /\ capacity \in Capacities
        /\ entries = <<>> /\ counts = <<>>
        /\ owners = [f \in Features |-> 0]
        /\ live = {} /\ inserted = 0
        /\ step = Ready

TypeOK == /\ capacity \in Capacities
          /\ DOMAIN entries = 1..Len(entries)
          /\ Len(entries) \in 0..MaxAdmissions
          /\ \A id \in DOMAIN entries : entries[id] \in Candidates
          /\ counts \in [DOMAIN entries -> 0..MaxFeatureOccurrences]
          /\ owners \in [Features -> 0..Len(entries)]
          /\ inserted \in 0..MaxAdmissions
          /\ live \subseteq 1..inserted
          /\ step \in [phase : {"ready", "rejected", "drawn", "reduce",
                                 "capacity", "lateReduce", "insert"},
                       priorLive : SUBSET IDs, losers : SUBSET IDs,
                       rejected : Candidates, draw : 0..MaxAdmissions]

\* The judge collects all claimable occurrences before it changes any owner.
\* Each repeat transfer debits the new owner. This cancels the extra credit
\* from counting every occurrence at first.
Claimable(f, size) == IF owners[f] = 0 THEN TRUE ELSE size < entries[owners[f]].size

RECURSIVE Transfer(_, _, _, _)
Transfer(claims, id, ownerMap, ownedCounts) ==
    IF claims = <<>>
    THEN [owners |-> ownerMap, counts |-> ownedCounts, losers |-> {}]
    ELSE LET f == Head(claims)
             loser == ownerMap[f]
             debit == loser # 0 /\ (Variant # "overcountDuplicates" \/ loser # id)
             updatedCounts == IF debit
                              THEN [ownedCounts EXCEPT ![loser] = @ - 1]
                              ELSE ownedCounts
             becameEmpty == IF debit THEN updatedCounts[loser] = 0 ELSE FALSE
             rest == Transfer(Tail(claims), id, [ownerMap EXCEPT ![f] = id], updatedCounts)
         IN [rest EXCEPT !.losers = IF becameEmpty THEN @ \cup {loser} ELSE @]

Judge(fs, size) ==
    LET candidate == [features |-> {fs[i] : i \in DOMAIN fs}, size |-> size]
        claims == SelectSeq(fs, LAMBDA f : Claimable(f, size))
        id == Len(entries) + 1
    IN /\ step.phase = "ready"
       /\ UNCHANGED <<capacity, live, inserted>>
       /\ IF claims = <<>>
          THEN /\ step' = [Ready EXCEPT !.phase = "rejected", !.rejected = candidate]
               /\ UNCHANGED <<entries, owners, counts>>
          ELSE /\ id \in IDs
               /\ LET result == Transfer(claims, id, owners, Append(counts, Len(claims)))
                  IN /\ entries' = Append(entries, candidate)
                     /\ owners' = result.owners
                     /\ counts' = result.counts
                     /\ step' = [Ready EXCEPT !.priorLive = live, !.losers = result.losers,
                                              !.phase = IF Variant = "capacityFirst"
                                                        THEN "capacity" ELSE "reduce"]

\* Removing a ledger loser is a no-op if it has already left the pool.
RemoveReduceLosers ==
    /\ step.phase \in {"reduce", "lateReduce"}
    /\ live' = live \ step.losers
    /\ step' = [step EXCEPT !.phase = IF @ = "reduce" THEN "capacity" ELSE "insert"]
    /\ UNCHANGED <<capacity, entries, owners, counts, inserted>>

\* At most one slot is needed. The model permits any resident as the victim.
\* The Swift pool chooses among these IDs using weight, size, and age.
MakeRoom ==
    /\ step.phase = "capacity"
    /\ step' = [step EXCEPT !.phase = IF Variant = "capacityFirst" THEN "lateReduce" ELSE "insert"]
    /\ IF Cardinality(live) < capacity
       THEN UNCHANGED <<live, owners, counts>>
       ELSE \E victim \in live :
             /\ live' = live \ {victim}
             /\ IF Variant = "forgetClaims"
                THEN /\ owners' = [f \in Features |-> IF owners[f] = victim THEN 0 ELSE owners[f]]
                     /\ counts' = [counts EXCEPT ![victim] = 0]
                ELSE UNCHANGED <<owners, counts>>
    /\ UNCHANGED <<capacity, entries, inserted>>

Insert == /\ step.phase = "insert"
          /\ inserted' = inserted + 1
          /\ live' = live \cup {inserted'}
          /\ step' = Ready
          /\ UNCHANGED <<capacity, entries, owners, counts>>

\* A decision can run only between admissions. Allow every live ID as a
\* possible draw. If there is no resident, the scheduler generates an input.
Decide == /\ step.phase = "ready"
          /\ \E id \in IF live = {} THEN {0} ELSE live :
               step' = [Ready EXCEPT !.phase = "drawn", !.draw = id]
          /\ UNCHANGED <<capacity, entries, owners, counts, live, inserted>>

FinishObservation == /\ step.phase \in {"rejected", "drawn"}
                     /\ step' = Ready
                     /\ UNCHANGED <<capacity, entries, owners, counts, live, inserted>>

Next == \/ \E fs \in FeatureLists, size \in Sizes : Judge(fs, size)
        \/ RemoveReduceLosers
        \/ MakeRoom
        \/ Insert
        \/ Decide
        \/ FinishObservation

Spec == Init /\ [][Next]_vars

\* Check the owners against the original feature sets in admission history.
\* Prefer the smallest witness for each feature, then the earliest ID.
Witnesses(f) == {id \in DOMAIN entries : f \in entries[id].features}

ClaimsMatchHistory ==
    \A f \in Features :
        LET witnesses == Witnesses(f)
            owner == owners[f]
        IN IF witnesses = {} THEN owner = 0
           ELSE /\ owner \in witnesses
                /\ \A id \in witnesses :
                     \/ entries[owner].size < entries[id].size
                     \/ entries[owner].size = entries[id].size /\ owner <= id

RejectionHasNoClaim ==
    step.phase = "rejected" =>
        \A f \in step.rejected.features :
            \E id \in Witnesses(f) : entries[id].size <= step.rejected.size

CountsMatchDistinctFeatures ==
    \A id \in DOMAIN entries : counts[id] = Cardinality({f \in Features : owners[f] = id})

ClaimOwners == {owners[f] : f \in Features} \ {0}
BetweenAdmissions == step.phase \in {"ready", "rejected", "drawn"}

PoolIDsMatchLedger == Len(entries) = IF BetweenAdmissions THEN inserted ELSE inserted + 1

LiveEntriesOwnFeatures == BetweenAdmissions => live \subseteq ClaimOwners

WithinCapacity == Cardinality(live) <= capacity

\* Count the old residents that still have a claim after judging. If these
\* residents already fit with the newcomer, keep all of them. If the pool is
\* still full, remove exactly one old resident.
RoomForExactlyOneNewEntry ==
    step.phase = "insert" =>
        LET entitled == step.priorLive \cap ClaimOwners
            count == Cardinality(entitled)
        IN /\ live \subseteq entitled
           /\ Cardinality(live) = IF count < capacity THEN count ELSE capacity - 1

DrawSelectsLiveEntry ==
    step.phase = "drawn" => IF step.draw = 0 THEN live = {} ELSE step.draw \in live

=============================================================================
