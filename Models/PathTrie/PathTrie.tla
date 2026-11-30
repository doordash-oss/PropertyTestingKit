---- MODULE PathTrie ----
EXTENDS Naturals, Sequences

CONSTANTS Edges, Iterations, SerializedBoundaries

VARIABLES iteration, phase, firstHits, pending, cursor, terminals, decisions

vars == <<iteration, phase, firstHits, pending, cursor, terminals, decisions>>

Measuring == "measuring"
Judged == "judged"
Resetting == "resetting"
Finished == "finished"
NoCallback == <<>>

CursorEdges == [i \in DOMAIN cursor |-> cursor[i].edge]

Init ==
    /\ iteration = 1
    /\ phase = Measuring
    /\ firstHits = <<>>
    /\ pending = NoCallback
    /\ cursor = <<>>
    /\ terminals = {}
    /\ decisions = <<>>

\* One emitter is enough to delay the observer after the bitmap changes.
RecordFirstHit(edge) ==
    /\ phase = Measuring \/ (~SerializedBoundaries /\ phase = Resetting)
    /\ pending = NoCallback
    /\ \A i \in DOMAIN firstHits : firstHits[i] # edge
    /\ firstHits' = Append(firstHits, edge)
    /\ pending' = <<[edge |-> edge, iteration |-> iteration]>>
    /\ UNCHANGED <<iteration, phase, cursor, terminals, decisions>>

\* A repeated hit leaves the bitmap and trie unchanged.
RepeatHit(edge) ==
    /\ phase = Measuring
    /\ pending = NoCallback
    /\ \E i \in DOMAIN firstHits : firstHits[i] = edge
    /\ UNCHANGED vars

Deliver ==
    /\ pending # NoCallback
    /\ phase # Finished
    /\ cursor' = Append(cursor, pending[1])
    /\ pending' = NoCallback
    /\ UNCHANGED <<iteration, phase, firstHits, terminals, decisions>>

Judge ==
    /\ phase = Measuring
    /\ ~SerializedBoundaries \/ pending = NoCallback
    /\ phase' = Judged
    /\ decisions' = Append(decisions, [
           recorded |-> firstHits,
           observed |-> CursorEdges,
           novel |-> CursorEdges \notin terminals])
    /\ terminals' = terminals \cup {CursorEdges}
    /\ UNCHANGED <<iteration, firstHits, pending, cursor>>

\* The strategy clears its cursor after judging. The next run clears the
\* bitmap and then calls the observer's reset hook.
ResetBitmap ==
    /\ phase = Judged
    /\ iteration < Iterations
    /\ iteration' = iteration + 1
    /\ phase' = Resetting
    /\ firstHits' = <<>>
    /\ cursor' = <<>>
    /\ UNCHANGED <<pending, terminals, decisions>>

ResetCursor ==
    /\ phase = Resetting
    /\ phase' = Measuring
    /\ cursor' = <<>>
    /\ UNCHANGED <<iteration, firstHits, pending, terminals, decisions>>

Finish ==
    /\ phase = Judged
    /\ iteration = Iterations
    /\ phase' = Finished
    /\ cursor' = <<>>
    /\ UNCHANGED <<iteration, firstHits, pending, terminals, decisions>>

Next ==
    \/ \E edge \in Edges : RecordFirstHit(edge) \/ RepeatHit(edge)
    \/ Deliver \/ Judge \/ ResetBitmap \/ ResetCursor \/ Finish

Spec == Init /\ [][Next]_vars

NoStaleCallback ==
    phase = Measuring => \A i \in DOMAIN cursor : cursor[i].iteration = iteration

FirstHitsAtJudgment ==
    \A i \in DOMAIN decisions : decisions[i].observed = decisions[i].recorded

ReplayRejectsDuplicates ==
    \A i, j \in DOMAIN decisions :
        (i < j /\ decisions[i].recorded = decisions[j].recorded) => ~decisions[j].novel

====
