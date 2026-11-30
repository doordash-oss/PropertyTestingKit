---- MODULE DrainProgress ----
EXTENDS Naturals

CONSTANTS Limit, CountIdleTimeouts, PendingAtLaunch

VARIABLES phase, pending, dispatches, idleWaits

vars == <<phase, pending, dispatches, idleWaits>>

InitialWait == "initial wait"
Draining == "draining"
PostDispatchWait == "post-dispatch wait"
Completed == "completed"
TimedOut == "timed out"

Init ==
    /\ phase = InitialWait
    /\ pending \in PendingAtLaunch
    /\ dispatches = 0
    /\ idleWaits = 0

Arrive ==
    /\ phase \in {InitialWait, Draining, PostDispatchWait}
    /\ ~pending
    /\ pending' = TRUE
    /\ UNCHANGED <<phase, dispatches, idleWaits>>

Complete ==
    /\ phase \in {InitialWait, Draining, PostDispatchWait}
    /\ phase' = Completed
    /\ UNCHANGED <<pending, dispatches, idleWaits>>

Advance ==
    \/ /\ phase = Draining
       /\ dispatches = Limit \/ idleWaits = Limit
       /\ phase' = TimedOut
       /\ UNCHANGED <<pending, dispatches, idleWaits>>
    \/ /\ phase \in {InitialWait, PostDispatchWait}
       /\ pending
       /\ phase' = Draining
       /\ UNCHANGED <<pending, dispatches, idleWaits>>
    \/ /\ phase = Draining
       /\ dispatches < Limit /\ idleWaits < Limit
       /\ pending
       /\ phase' = IF CountIdleTimeouts THEN Draining ELSE PostDispatchWait
       /\ pending' = FALSE
       /\ dispatches' = dispatches + 1
       /\ idleWaits' = 0
    \/ /\ ~pending
       /\ idleWaits < Limit
       /\ phase = Draining \/ (CountIdleTimeouts /\ phase = InitialWait)
       /\ phase' = Draining
       /\ idleWaits' = idleWaits + 1
       /\ UNCHANGED <<pending, dispatches>>

Next == Arrive \/ Complete \/ Advance

\* The environment may stop delivering jobs. The drain thread and its
\* timed waits can still make progress when enabled.
Spec == Init /\ [][Next]_vars /\ WF_vars(Advance)

WithinLimits == dispatches \in 0..Limit /\ idleWaits \in 0..Limit

TimeoutRequiresLimit ==
    phase = TimedOut => dispatches = Limit \/ idleWaits = Limit

Terminates == <>(phase \in {Completed, TimedOut})

====
