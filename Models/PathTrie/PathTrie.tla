---- MODULE PathTrie ----
EXTENDS Naturals, Sequences

\* This model follows one measurement context. All modeled hits are eligible
\* for observation. At most one hit can wait for its observer callback.
\* TLC gets the set of edge IDs and the number of iterations from the config.
\* SerializedBoundaries is TRUE for the recorder with the lock. FALSE lets
\* TLC try the overlaps that the old recorder allowed.
CONSTANTS Edges, Iterations, SerializedBoundaries

\* iteration and phase track the progress of the fuzz loop.
\* firstHits stores the edges whose bitmap bits are set, in first-hit order.
\* pending holds an edge and its iteration number until the callback runs.
\* cursor holds the same kind of records for the path the trie has observed.
\* terminals holds the ordered paths that have already reached judgment.
\* decisions saves the bitmap order, trie order, and verdict at each judgment.
VARIABLES iteration, phase, firstHits, pending, cursor, terminals, decisions

\* List all state variables for UNCHANGED and for the stuttering rule in Spec.
vars == <<iteration, phase, firstHits, pending, cursor, terminals, decisions>>

\* Measuring accepts hits. Judged means the loop has made its novelty decision.
\* Resetting is the interval after the bitmap clear and before the reset hook
\* finishes. Finished ends the last iteration.
Measuring == "measuring"
Judged == "judged"
Resetting == "resetting"
Finished == "finished"

\* An empty sequence means there is no callback. A pending callback is a
\* one-element sequence, so Deliver can read its record at index 1.
NoCallback == <<>>

\* Keep the order and extract only the edge IDs. The real trie uses these IDs
\* to compare paths. The iteration numbers let the model detect late delivery.
CursorEdges == [i \in DOMAIN cursor |-> cursor[i].edge]

\* Start at the first measurement with an empty bitmap, trie, and history.
Init ==
    /\ iteration = 1
    /\ phase = Measuring
    /\ firstHits = <<>>
    /\ pending = NoCallback
    /\ cursor = <<>>
    /\ terminals = {}
    /\ decisions = <<>>

\* In each action, an unprimed variable is its current value. A prime gives
\* its value after the action. UNCHANGED carries the listed values forward.

\* The C recorder sets a previously clear bitmap bit. Save the edge and its
\* current iteration for later delivery. In the old recorder, this step can
\* also run after the bitmap clear while the cursor reset is still pending.
RecordFirstHit(edge) ==
    /\ phase = Measuring \/ (~SerializedBoundaries /\ phase = Resetting)
    /\ pending = NoCallback
    /\ \A i \in DOMAIN firstHits : firstHits[i] # edge
    /\ firstHits' = Append(firstHits, edge)
    /\ pending' = <<[edge |-> edge, iteration |-> iteration]>>
    /\ UNCHANGED <<iteration, phase, cursor, terminals, decisions>>

\* The bit is already set, so the PathTrie observer skips this hit. This
\* action leaves the state unchanged and adds no new states for TLC to check.
RepeatHit(edge) ==
    /\ phase = Measuring
    /\ pending = NoCallback
    /\ \E i \in DOMAIN firstHits : firstHits[i] = edge
    /\ UNCHANGED vars

\* The observer callback advances the trie with the saved edge. Keep its
\* original iteration number even if the fuzz loop has moved on. This lets
\* TLC see when a late callback reaches the next iteration's cursor.
Deliver ==
    /\ pending # NoCallback
    /\ phase # Finished
    /\ cursor' = Append(cursor, pending[1])
    /\ pending' = NoCallback
    /\ UNCHANGED <<iteration, phase, firstHits, terminals, decisions>>

\* This is the trie's novelty decision. The locked recorder waits for a
\* pending callback before it judges. Save both edge sequences at this point
\* so the invariants can compare them after later resets.
\*
\* A path is novel if its exact sequence is absent from terminals. For
\* example, <<A>> and <<A, B>> can each become terminal on their own.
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

\* Fold two operations into this step. The strategy clears the cursor after
\* judgment, and the next iteration clears the coverage bitmap. terminals
\* and decisions carry over. Any pending callback also keeps its old record.
ResetBitmap ==
    /\ phase = Judged
    /\ iteration < Iterations
    /\ iteration' = iteration + 1
    /\ phase' = Resetting
    /\ firstHits' = <<>>
    /\ cursor' = <<>>
    /\ UNCHANGED <<pending, terminals, decisions>>

\* The observer's reset hook clears the cursor again. The lock stops a new
\* first hit between ResetBitmap and ResetCursor. Without the lock, that hit
\* can set a bit and reach the trie, then this step can erase it from the trie
\* while the bit stays set.
ResetCursor ==
    /\ phase = Resetting
    /\ phase' = Measuring
    /\ cursor' = <<>>
    /\ UNCHANGED <<iteration, firstHits, pending, terminals, decisions>>

\* Stop after judgment on the last iteration. Clear the cursor as the
\* strategy does after every judgment and retain the history for checking.
Finish ==
    /\ phase = Judged
    /\ iteration = Iterations
    /\ phase' = Finished
    /\ cursor' = <<>>
    /\ UNCHANGED <<iteration, firstHits, pending, terminals, decisions>>

\* From each state, TLC explores every enabled action and every eligible edge
\* choice. The order of the alternatives gives them no priority.
Next ==
    \/ \E edge \in Edges : RecordFirstHit(edge) \/ RepeatHit(edge)
    \/ Deliver \/ Judge \/ ResetBitmap \/ ResetCursor \/ Finish

\* Start in Init. At each step, take an action from Next or leave the state
\* unchanged. This last option is called stuttering. The model sets no
\* deadline or fairness rule for when an enabled action must run.
Spec == Init /\ [][Next]_vars

\* During measurement, each edge in the cursor must belong to this iteration.
\* The overlap config can deliver a callback from before the last reset.
NoStaleCallback ==
    phase = Measuring => \A i \in DOMAIN cursor : cursor[i].iteration = iteration

\* Each judgment must see all first hits in the order the recorder set their
\* bits. In the old recorder, judgment can run while delivery is still pending.
FirstHitsAtJudgment ==
    \A i \in DOMAIN decisions : decisions[i].observed = decisions[i].recorded

\* If two judgments have the same recorded sequence, the later one must be
\* a duplicate. The comparison uses the record of bitmap updates. If a reset
\* erased an observed edge in only one run, the trie could see different paths.
ReplayRejectsDuplicates ==
    \A i, j \in DOMAIN decisions :
        (i < j /\ decisions[i].recorded = decisions[j].recorded) => ~decisions[j].novel

====
