---- MODULE DrainProgress ----
EXTENDS Naturals

CONSTANTS Limit, CountIdleTimeouts, PendingAtLaunch

VARIABLES phase, pending, dispatches, idleWaits, cancellationRequested

vars == <<phase, pending, dispatches, idleWaits, cancellationRequested>>

InitialWait == "initial wait"
Draining == "draining"
PostDispatchWait == "post-dispatch wait"
Completed == "completed"
TimedOut == "timed out"
Cancelled == "cancelled"

RunningPhases == {InitialWait, Draining, PostDispatchWait}

Init ==
    /\ phase = InitialWait
    /\ pending \in PendingAtLaunch
    /\ dispatches = 0
    /\ idleWaits = 0
    /\ cancellationRequested = FALSE

Arrive ==
    /\ phase \in RunningPhases
    /\ ~pending
    /\ pending' = TRUE
    /\ UNCHANGED <<phase, dispatches, idleWaits, cancellationRequested>>

Complete ==
    /\ phase \in RunningPhases
    /\ phase' = Completed
    /\ UNCHANGED <<pending, dispatches, idleWaits, cancellationRequested>>

TimeOut ==
    /\ phase = Draining
    /\ dispatches = Limit \/ idleWaits = Limit
    /\ phase' = TimedOut
    /\ UNCHANGED <<pending, dispatches, idleWaits, cancellationRequested>>

EnterDraining ==
    /\ phase \in {InitialWait, PostDispatchWait}
    /\ pending
    /\ phase' = Draining
    /\ UNCHANGED <<pending, dispatches, idleWaits, cancellationRequested>>

DispatchPending ==
    /\ phase = Draining
    /\ dispatches < Limit /\ idleWaits < Limit
    /\ pending
    /\ phase' = IF CountIdleTimeouts THEN Draining ELSE PostDispatchWait
    /\ pending' = FALSE
    /\ dispatches' = dispatches + 1
    /\ idleWaits' = 0
    /\ UNCHANGED cancellationRequested

CountIdleWait ==
    /\ ~pending
    /\ idleWaits < Limit
    /\ phase = Draining \/ (CountIdleTimeouts /\ phase = InitialWait)
    /\ phase' = Draining
    /\ idleWaits' = idleWaits + 1
    /\ UNCHANGED <<pending, dispatches, cancellationRequested>>

RequestCancellation ==
    /\ phase \in RunningPhases
    /\ ~cancellationRequested
    /\ cancellationRequested' = TRUE
    /\ UNCHANGED <<phase, pending, dispatches, idleWaits>>

ObserveCancellation ==
    /\ phase \in RunningPhases
    /\ cancellationRequested
    /\ phase' = Cancelled
    /\ UNCHANGED <<pending, dispatches, idleWaits, cancellationRequested>>

Advance ==
    \/ ObserveCancellation
    \/ /\ ~cancellationRequested
       /\ (TimeOut \/ EnterDraining \/ DispatchPending \/ CountIdleWait)

Next == Arrive \/ Complete \/ RequestCancellation \/ Advance

\* The environment may stop delivering jobs. The drain thread and its
\* timed waits can still make progress when enabled.
Spec == Init /\ [][Next]_vars /\ WF_vars(Advance)

WithinLimits == dispatches \in 0..Limit /\ idleWaits \in 0..Limit

TimeoutRequiresLimit ==
    phase = TimedOut => dispatches = Limit \/ idleWaits = Limit

Terminates == <>(phase \in {Completed, TimedOut, Cancelled})

\* A completed result can take precedence when completion and cancellation race.
CancellationEndsDrain ==
    [](cancellationRequested => <>(phase \in {Completed, Cancelled}))

====
