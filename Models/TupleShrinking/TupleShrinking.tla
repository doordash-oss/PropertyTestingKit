---------------------------- MODULE TupleShrinking ----------------------------
EXTENDS Integers, Sequences, TLC

CONSTANTS ComponentCount, MaxRank, MaxExecutions, AttemptsPerComponent, Variant

ASSUME /\ ComponentCount >= 2
       /\ MaxRank >= 1
       /\ MaxExecutions \in Nat
       /\ AttemptsPerComponent >= 1
       /\ Variant \in {"shared", "perComponentCount", "perComponentTime",
                       "acceptInterrupted", "ignoreCancellation"}

Components == 1..ComponentCount
Done == ComponentCount + 1
Inputs == [Components -> 0..MaxRank]
NoCandidate == <<>>
Outcomes == {"reproduced", "passed", "unresolved", "interrupted"}

\* A fixed failure oracle on the full tuple. Reducing either end alone can
\* preserve the failure. Reducing both ends to zero can make the test pass.
Fails(input) == input[1] = MaxRank \/ input[ComponentCount] > 0

VARIABLES component, current, pending, attempts, localAttempts,
          cancelled, deadlineAt, startedAfterStop, acceptedWithoutConfirmation

vars == <<component, current, pending, attempts, localAttempts,
          cancelled, deadlineAt, startedAfterStop, acceptedWithoutConfirmation>>

TypeOK ==
    /\ component \in 1..Done
    /\ current \in Inputs
    /\ pending \in Inputs \cup {NoCandidate}
    /\ attempts \in 0..(ComponentCount * AttemptsPerComponent)
    /\ localAttempts \in 0..AttemptsPerComponent
    /\ cancelled \in BOOLEAN
    /\ deadlineAt \in 0..ComponentCount
    /\ startedAfterStop \in BOOLEAN
    /\ acceptedWithoutConfirmation \in BOOLEAN

Init ==
    /\ component = 1
    /\ current = [i \in Components |-> MaxRank]
    /\ pending = NoCandidate
    /\ attempts = 0
    /\ localAttempts = 0
    /\ cancelled = FALSE
    /\ deadlineAt = 0
    /\ startedAfterStop = FALSE
    /\ acceptedWithoutConfirmation = FALSE

\* Start a replay for one component of the current tuple. LocalAttempts also
\* bounds candidate generation, including when the mutant uses a local limit.
StartReplay ==
    /\ component \in Components
    /\ pending = NoCandidate
    /\ localAttempts < AttemptsPerComponent
    /\ IF Variant = "perComponentCount"
          THEN localAttempts < MaxExecutions
          ELSE attempts < MaxExecutions
    /\ IF Variant = "perComponentTime"
          THEN deadlineAt # component
          ELSE deadlineAt = 0
    /\ ~cancelled \/ Variant = "ignoreCancellation"
    /\ \E rank \in 0..(current[component] - 1):
           pending' = [current EXCEPT ![component] = rank]
    /\ attempts' = attempts + 1
    /\ localAttempts' = localAttempts + 1
    /\ startedAfterStop' = (startedAfterStop \/ cancelled \/ deadlineAt # 0)
    /\ UNCHANGED <<component, current, cancelled, deadlineAt,
                    acceptedWithoutConfirmation>>

\* A returned or thrown result can be inconclusive. If the shrinker observes
\* cancellation after the await, the replay counts as interrupted. A deadline
\* can pass during a replay. A confirmed failure can still be accepted then.
ReplayCanReturn(outcome) ==
    IF cancelled THEN outcome = "interrupted"
    ELSE \/ outcome \in {"unresolved", "interrupted"}
         \/ outcome = "reproduced" /\ Fails(pending)
         \/ outcome = "passed" /\ ~Fails(pending)

CompleteReplay(outcome) ==
    /\ pending # NoCandidate
    /\ ReplayCanReturn(outcome)
    /\ LET accept == outcome = "reproduced" \/
                      (Variant = "acceptInterrupted" /\ outcome = "interrupted")
       IN /\ current' = IF accept THEN pending ELSE current
          /\ acceptedWithoutConfirmation' = (acceptedWithoutConfirmation \/
                    (accept /\ (outcome # "reproduced" \/ cancelled)))
    /\ pending' = NoCandidate
    /\ UNCHANGED <<component, attempts, localAttempts, cancelled, deadlineAt,
                    startedAfterStop>>

\* A component can run out of candidates. Move to the next component after
\* all its replays return, and carry the current tuple and total attempts.
Advance ==
    /\ component \in Components
    /\ pending = NoCandidate
    /\ component' = component + 1
    /\ localAttempts' = 0
    /\ UNCHANGED <<current, pending, attempts, cancelled, deadlineAt,
                    startedAfterStop, acceptedWithoutConfirmation>>

ObserveCancellation ==
    /\ component \in Components
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ UNCHANGED <<component, current, pending, attempts, localAttempts,
                    deadlineAt, startedAfterStop, acceptedWithoutConfirmation>>

\* Record where the shared deadline first expires. In the timeout mutant,
\* later components can still start replays because their timers reset.
ObserveDeadline ==
    /\ component \in Components
    /\ deadlineAt = 0
    /\ deadlineAt' = component
    /\ UNCHANGED <<component, current, pending, attempts, localAttempts,
                    cancelled, startedAfterStop, acceptedWithoutConfirmation>>

Next ==
    \/ StartReplay
    \/ \E outcome \in Outcomes: CompleteReplay(outcome)
    \/ Advance
    \/ ObserveCancellation
    \/ ObserveDeadline
    \/ component = Done /\ UNCHANGED vars

Spec == Init /\ [][Next]_vars

\* The checks use the total count, an independent tuple oracle, and the two
\* history bits. The history bits record violations and never enable actions.
AttemptsWithinBudget == attempts <= MaxExecutions
NoNewAttemptsAfterStop == ~startedAfterStop
CurrentInputStillFails == Fails(current)
AcceptedReplaysWereConfirmed == ~acceptedWithoutConfirmation

===============================================================================
