---- MODULE SessionRouting ----
CONSTANTS Sessions, Jobs, CloseQueues

VARIABLES phase, hook, destination, location

vars == <<phase, hook, destination, location>>

Unregistered == "unregistered"
Active == "active"
Retired == "retired"
Unrouted == "unrouted"
LookingUp == "session found"
Queued == "queued"
Dispatched == "dispatched"
Forwarded == "forwarded"
NoSession == "no session"
Router == "router"
\* The saved hook can be nil in Swift.
PreviousHook == "previous hook"

ActiveSessions == {s \in Sessions : phase[s] = Active}

Init ==
    /\ phase = [s \in Sessions |-> Unregistered]
    /\ hook = PreviousHook
    /\ destination = [j \in Jobs |-> NoSession]
    /\ location = [j \in Jobs |-> Unrouted]

Register(s) ==
    /\ phase[s] = Unregistered
    /\ phase' = [phase EXCEPT ![s] = Active]
    /\ hook' = Router
    /\ UNCHANGED <<destination, location>>

\* The hook finds a session before it acquires the queue lock.
BeginRoute(j, s) ==
    /\ location[j] = Unrouted
    /\ destination' = [destination EXCEPT ![j] = s]
    /\ location' = [location EXCEPT ![j] =
          IF s \in ActiveSessions THEN LookingUp ELSE Forwarded]
    /\ UNCHANGED <<phase, hook>>

FinishRoute(j) ==
    /\ location[j] = LookingUp
    /\ location' = [location EXCEPT ![j] =
          IF CloseQueues /\ phase[destination[j]] = Retired
          THEN Forwarded ELSE Queued]
    /\ UNCHANGED <<phase, hook, destination>>

Dispatch(j) ==
    /\ location[j] = Queued
    /\ destination[j] \in ActiveSessions
    /\ location' = [location EXCEPT ![j] = Dispatched]
    /\ UNCHANGED <<phase, hook, destination>>

\* Completion or the drain limit can stop a session with jobs in its queue.
Retire(s) ==
    /\ phase[s] = Active
    /\ phase' = [phase EXCEPT ![s] = Retired]
    /\ hook' = IF ActiveSessions = {s} THEN PreviousHook ELSE hook
    /\ location' = [j \in Jobs |->
          IF CloseQueues /\ destination[j] = s /\ location[j] = Queued
          THEN Forwarded ELSE location[j]]
    /\ UNCHANGED destination

Next ==
    \/ \E s \in Sessions : Register(s) \/ Retire(s)
    \/ \E j \in Jobs :
         FinishRoute(j) \/ Dispatch(j)
         \/ \E s \in Sessions \cup {NoSession} : BeginRoute(j, s)

HookLifetime ==
    hook = IF ActiveSessions = {} THEN PreviousHook ELSE Router

NoStrandedJobs ==
    \A j \in Jobs : location[j] = Queued => destination[j] \in ActiveSessions

NoLateQueueAppend ==
    [][\A j \in Jobs :
        (location[j] = LookingUp /\ location'[j] = Queued)
        => destination[j] \in ActiveSessions]_vars

====
