---------------------- MODULE ScheduledTaskLifetime ----------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Root, Children, DetachedChildren, CompletionRule, RegisterAtSpawn
ASSUME /\ IsFiniteSet(Children)
       /\ Children # {}
       /\ Root \notin Children
       /\ DetachedChildren \subseteq Children
       /\ RegisterAtSpawn \in BOOLEAN
       /\ CompletionRule \in {"join", "body", "emptyQueue"}

Tasks == {Root} \cup Children
Terminal == {"passed", "failed", "cancelled", "limited"}

VARIABLES taskState, bodyResult, cancelRequested, limitReached, outcome,
          wokenAfterBody, spawnedAfterWake, registeredDetached

vars == <<taskState, bodyResult, cancelRequested, limitReached, outcome,
          wokenAfterBody, spawnedAfterWake, registeredDetached>>

At(state) == {t \in Tasks : taskState[t] = state}

LiveTasks == At("queued") \cup At("running") \cup At("suspended")

\* The root and ordinary children own the lifetime value through task locals.
\* A managed detached task owns it through the helper's capture and binding.
Owners == LiveTasks \ (DetachedChildren \ registeredDetached)

Init ==
    /\ taskState = [t \in Tasks |-> IF t = Root THEN "queued" ELSE "unused"]
    /\ bodyResult = "pending"
    /\ cancelRequested = FALSE
    /\ limitReached = FALSE
    /\ outcome = "open"
    /\ wokenAfterBody = {}
    /\ spawnedAfterWake = FALSE
    /\ registeredDetached = {}

\* A child receives its reference before the runtime can schedule it.
\* The creator can be a child that is still live after the root returns.
Spawn(t) ==
    /\ outcome = "open"
    /\ At("running") # {}
    /\ taskState[t] = "unused"
    /\ taskState' = [taskState EXCEPT ![t] = "queued"]
    /\ spawnedAfterWake' = (spawnedAfterWake \/
                             (t \in DetachedChildren /\ (At("running") \cap wokenAfterBody) # {}))
    /\ registeredDetached' = IF RegisterAtSpawn /\ t \in DetachedChildren
                             THEN registeredDetached \cup {t}
                             ELSE registeredDetached
    /\ UNCHANGED <<bodyResult, cancelRequested, limitReached, outcome,
                   wokenAfterBody>>

\* The drain dispatches one queued task at a time. The schedule bytes select
\* the task. Their values do not affect the completion rule.
Dispatch(t) ==
    /\ outcome = "open"
    /\ At("running") = {}
    /\ taskState[t] = "queued"
    /\ ~cancelRequested /\ ~limitReached
    /\ taskState' = [taskState EXCEPT ![t] = "running"]
    /\ registeredDetached' = IF t \in DetachedChildren
                             THEN registeredDetached \cup {t}
                             ELSE registeredDetached
    /\ UNCHANGED <<bodyResult, cancelRequested, limitReached, outcome,
                   wokenAfterBody, spawnedAfterWake>>

\* Yield keeps the task runnable. Suspension takes it out of the queue.
Pause(t, state) ==
    /\ outcome = "open"
    /\ taskState[t] = "running"
    /\ taskState' = [taskState EXCEPT ![t] = state]
    /\ UNCHANGED <<bodyResult, cancelRequested, limitReached, outcome,
                   wokenAfterBody, spawnedAfterWake, registeredDetached>>

\* A continuation can become runnable after the root has returned.
Resume(t) ==
    /\ outcome = "open"
    /\ taskState[t] = "suspended"
    /\ taskState' = [taskState EXCEPT ![t] = "queued"]
    /\ wokenAfterBody' = (IF bodyResult # "pending" THEN wokenAfterBody \cup {t} ELSE wokenAfterBody)
    /\ UNCHANGED <<bodyResult, cancelRequested, limitReached, outcome,
                   spawnedAfterWake, registeredDetached>>

\* Returning or throwing ends the root binding. A child's copy lasts until
\* that task finishes. Combine task completion and reference release in one
\* action because the drain cannot exit while it dispatches a task segment.
Finish(t, result) ==
    /\ outcome = "open"
    /\ taskState[t] = "running"
    /\ taskState' = [taskState EXCEPT ![t] = "finished"]
    /\ bodyResult' = IF t = Root THEN result ELSE bodyResult
    /\ UNCHANGED <<cancelRequested, limitReached, outcome,
                   wokenAfterBody, spawnedAfterWake, registeredDetached>>

EndSegment ==
    \E t \in Tasks :
        \/ Pause(t, "queued")
        \/ Pause(t, "suspended")
        \/ \E result \in {"passed", "failed"} : Finish(t, result)

RequestCancellation ==
    /\ outcome = "open" /\ ~cancelRequested
    /\ cancelRequested' = TRUE
    /\ UNCHANGED <<taskState, bodyResult, limitReached, outcome,
                   wokenAfterBody, spawnedAfterWake, registeredDetached>>

ReachLimit ==
    /\ outcome = "open" /\ ~limitReached
    /\ At("running") = {}
    /\ limitReached' = TRUE
    /\ UNCHANGED <<taskState, bodyResult, cancelRequested, outcome,
                   wokenAfterBody, spawnedAfterWake, registeredDetached>>

\* Compare the target with the current body-only rule and a possible
\* queue-only fix. In the target, the last release makes completion visible.
CanReturnResult ==
    /\ bodyResult # "pending"
    /\ CASE CompletionRule = "join" -> Owners = {}
         [] CompletionRule = "body" -> TRUE
         [] CompletionRule = "emptyQueue" -> At("queued") = {}

Return ==
    /\ outcome = "open" /\ At("running") = {}
    /\ CanReturnResult \/ cancelRequested \/ limitReached
    /\ outcome' = IF CanReturnResult THEN bodyResult
                  ELSE IF cancelRequested THEN "cancelled" ELSE "limited"
    /\ UNCHANGED <<taskState, bodyResult, cancelRequested, limitReached,
                   wokenAfterBody, spawnedAfterWake, registeredDetached>>

Next ==
    \/ \E t \in Children : Spawn(t)
    \/ \E t \in Tasks : Dispatch(t) \/ Resume(t)
    \/ EndSegment
    \/ RequestCancellation
    \/ ReachLimit
    \/ Return

\* A dispatched segment eventually returns control to the drain. The drain
\* then returns if a result or an abort is visible. No fairness rule forces
\* the environment to resume a continuation.
Spec == Init /\ [][Next]_vars /\ WF_vars(EndSegment) /\ WF_vars(Return)

TypeOK ==
    /\ taskState \in [Tasks -> {"unused", "queued", "running", "suspended", "finished"}]
    /\ taskState[Root] # "unused"
    /\ bodyResult \in {"pending", "passed", "failed"}
    /\ (bodyResult # "pending") = (taskState[Root] = "finished")
    /\ cancelRequested \in BOOLEAN /\ limitReached \in BOOLEAN
    /\ outcome \in {"open"} \cup Terminal
    /\ wokenAfterBody \subseteq Tasks /\ spawnedAfterWake \in BOOLEAN
    /\ registeredDetached \subseteq (DetachedChildren \ At("unused"))

OneRunningTask == Cardinality(At("running")) <= 1

\* Check the actual task states at the point that a body result leaves the
\* session. A body that threw has the same lifetime rule as a passing body.
ResultIsQuiescent ==
    outcome \in {"passed", "failed"} =>
        \A t \in Tasks : taskState[t] \in {"unused", "finished"}

AbortNeedsReason ==
    /\ outcome = "cancelled" => cancelRequested
    /\ outcome = "limited" => limitReached /\ ~cancelRequested

\* Use the specification state, not the selected completion rule, to state
\* when the drain owes the caller its result.
QuiescenceReturnsResult ==
    (outcome = "open" /\ bodyResult # "pending" /\ LiveTasks = {})
        ~> (outcome = bodyResult)

AbortReturns ==
    (outcome = "open" /\ (cancelRequested \/ limitReached)) ~> (outcome \in Terminal)

\* The witness configuration asks TLC to reach this trace and violate the
\* invariant. A suspended child wakes after the body returns and starts a
\* managed detached task. The drain returns the body result after both finish.
NoJoinAfterWakeAndSpawn ==
    ~(outcome = "passed" /\ spawnedAfterWake)

=============================================================================
