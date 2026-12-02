---- MODULE ScheduledCancellation ----
EXTENDS TLC

CONSTANTS Sessions, HonorCancellation

VARIABLES state, hook
vars == <<state, hook>>

\* Each caller owns one test task and one drain. `sampledBody` is the result
\* visible when the drain reads completion. The test can finish after that
\* read, including while the drain is choosing a result or closing the queue.
Phases == {"ready", "draining", "observing", "closing", "closed", "returned"}
BodyResults == {"pending", "passed", "failed"}
Outcomes == BodyResults \cup {"cancelled", "timed out"}
OwnsHook(s) == state[s].phase \in {"draining", "observing", "closing"}

Init ==
    /\ state = [s \in Sessions |-> [phase |-> "ready", started |-> FALSE, callerCancelled |-> FALSE,
        body |-> "pending", childCancelled |-> FALSE, limit |-> FALSE,
        sampledBody |-> "pending", sampledCancel |-> FALSE, outcome |-> "pending",
        queued |-> FALSE, forwarded |-> FALSE]]
    /\ hook = "previous"

TypeOK ==
    /\ state \in [Sessions -> [phase: Phases, started: BOOLEAN, callerCancelled: BOOLEAN,
        body: BodyResults, childCancelled: BOOLEAN, limit: BOOLEAN,
        sampledBody: BodyResults, sampledCancel: BOOLEAN, outcome: Outcomes,
        queued: BOOLEAN, forwarded: BOOLEAN]]
    /\ hook \in {"previous", "routing"}

\* An already cancelled caller can return without installing the hook or
\* starting a test. A cancellation after registration goes through teardown.
Begin(s) ==
    /\ state[s].phase = "ready"
    /\ IF HonorCancellation /\ state[s].callerCancelled
       THEN /\ state' = [state EXCEPT ![s].phase = "returned",
               ![s].sampledCancel = TRUE, ![s].outcome = "cancelled"]
            /\ UNCHANGED hook
       ELSE /\ state' = [state EXCEPT ![s].phase = "draining", ![s].started = TRUE]
            /\ hook' = "routing"

Cancel(s) ==
    /\ state[s].phase \in {"ready", "draining", "observing"}
    /\ ~state[s].callerCancelled
    /\ state' = [state EXCEPT ![s].callerCancelled = TRUE]
    /\ UNCHANGED hook

FinishBody(s, verdict) ==
    /\ state[s].phase \in {"draining", "observing", "closing", "closed"}
    /\ state[s].body = "pending"
    /\ state' = [state EXCEPT ![s].body = verdict]
    /\ UNCHANGED hook

LimitReached(s) ==
    /\ state[s].phase = "draining"
    /\ ~state[s].limit
    /\ state' = [state EXCEPT ![s].limit = TRUE]
    /\ UNCHANGED hook

\* One queue slot stands for any remaining jobs. The routing model checks the
\* job-level transitions, including an enqueue that already found the session.
Enqueue(s) ==
    /\ OwnsHook(s)
    /\ ~state[s].queued
    /\ state' = [state EXCEPT ![s].queued = TRUE]
    /\ UNCHANGED hook

ReadCompletion(s) ==
    /\ state[s].phase = "draining"
    /\ \/ state[s].body # "pending"
       \/ state[s].limit
       \/ HonorCancellation /\ state[s].callerCancelled
    /\ state' = [state EXCEPT ![s].phase = "observing", ![s].sampledBody = state[s].body]
    /\ UNCHANGED hook

ChooseResult(s) ==
    /\ state[s].phase = "observing"
    /\ LET result == IF state[s].sampledBody # "pending" THEN state[s].sampledBody
                     ELSE IF HonorCancellation /\ state[s].callerCancelled THEN "cancelled"
                     ELSE "timed out"
       IN state' = [state EXCEPT ![s].phase = "closing",
           ![s].sampledCancel = state[s].callerCancelled, ![s].outcome = result]
    /\ UNCHANGED hook

Close(s) ==
    /\ state[s].phase = "closing"
    /\ state' = [state EXCEPT ![s].phase = "closed"]
    /\ hook' = IF \E other \in Sessions \ {s}: OwnsHook(other) THEN "routing" ELSE "previous"

Return(s) ==
    /\ state[s].phase = "closed"
    /\ state' = [state EXCEPT ![s].phase = "returned", ![s].queued = FALSE,
        ![s].forwarded = state[s].queued,
        ![s].childCancelled = state[s].sampledBody = "pending"]
    /\ UNCHANGED hook

Next == \E s \in Sessions:
    \/ Begin(s) \/ Cancel(s) \/ LimitReached(s) \/ Enqueue(s)
    \/ \E verdict \in BodyResults \ {"pending"}: FinishBody(s, verdict)
    \/ ReadCompletion(s) \/ ChooseResult(s) \/ Close(s) \/ Return(s)

\* Once the drain can stop, assume its current dispatch or wait returns.
\* The test itself may stay suspended or ignore the cancellation request.
Spec == Init /\ [][Next]_vars
    /\ \A s \in Sessions: WF_vars(Begin(s)) /\ WF_vars(ReadCompletion(s))
        /\ WF_vars(ChooseResult(s)) /\ WF_vars(Close(s)) /\ WF_vars(Return(s))

HookLifetime == (hook = "routing") <=> (\E s \in Sessions: OwnsHook(s))

ObservedResultWins == \A s \in Sessions:
    state[s].outcome # "pending" /\ state[s].sampledBody # "pending"
        => state[s].outcome = state[s].sampledBody

CancellationWinsOverLimit == \A s \in Sessions:
    state[s].sampledBody = "pending" /\ state[s].sampledCancel => state[s].outcome = "cancelled"

TimeoutNeedsLimit == \A s \in Sessions: state[s].outcome = "timed out" => state[s].limit

ReturnReleasesQueue == \A s \in Sessions: state[s].phase = "returned" => ~state[s].queued

AbortedDrainCancelsBody == \A s \in Sessions:
    state[s].phase = "returned" /\ state[s].sampledBody = "pending"
        /\ state[s].started => state[s].childCancelled

CancelledCallerReturns == \A s \in Sessions:
    state[s].callerCancelled ~> state[s].phase = "returned"

NoCancelledSessionWithActiveSibling == ~\E s \in Sessions:
    /\ state[s].phase = "returned"
    /\ state[s].outcome = "cancelled"
    /\ state[s].childCancelled /\ state[s].forwarded
    /\ \E other \in Sessions \ {s}: OwnsHook(other)

====
