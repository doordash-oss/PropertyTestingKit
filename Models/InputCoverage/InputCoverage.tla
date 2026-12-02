---- MODULE InputCoverage ----
EXTENDS Naturals

CONSTANTS LastInput, Children, ExpireHandles, ValidateBeforeWrite

VARIABLES input, phase, liveHandle, origin, selectedHandle, writes, rejectedOldWrite
vars == <<input, phase, liveHandle, origin, selectedHandle, writes, rejectedOldWrite>>

Inputs == 1..LastInput
Phases == {"ready", "running", "closed"}
Handles == 0..LastInput
HandleOf(i) == IF ExpireHandles THEN i ELSE 1

Init ==
    /\ input = 0
    /\ phase = "ready"
    /\ liveHandle = 0
    /\ origin = [child \in Children |-> 0]
    /\ selectedHandle = [child \in Children |-> 0]
    /\ writes = {}
    /\ rejectedOldWrite = FALSE

TypeOK ==
    /\ input \in Handles
    /\ phase \in Phases
    /\ liveHandle \in Handles
    /\ origin \in [Children -> Handles]
    /\ selectedHandle \in [Children -> Handles]
    /\ writes \subseteq Inputs \X Inputs \X Phases
    /\ rejectedOldWrite \in BOOLEAN

\* Each input reuses the same buffer. Clear it only after the prior scope closes.
Reset ==
    /\ phase \in {"ready", "closed"}
    /\ input < LastInput
    /\ input' = input + 1
    /\ phase' = "running"
    /\ liveHandle' = HandleOf(input')
    /\ writes' = {}
    /\ UNCHANGED <<origin, selectedHandle, rejectedOldWrite>>

Spawn(child) ==
    /\ phase = "running"
    /\ origin[child] = 0
    /\ origin' = [origin EXCEPT ![child] = input]
    /\ UNCHANGED <<input, phase, liveHandle, selectedHandle, writes, rejectedOldWrite>>

\* Resolving a route holds a reference to the context. It does not reserve the
\* buffer for the original input. A thread cache can hold the same information.
Resolve(child) ==
    /\ origin[child] # 0
    /\ selectedHandle[child] = 0
    /\ liveHandle = HandleOf(origin[child])
    /\ selectedHandle' = [selectedHandle EXCEPT ![child] = liveHandle]
    /\ UNCHANGED <<input, phase, liveHandle, origin, writes, rejectedOldWrite>>

Close ==
    /\ phase = "running"
    /\ phase' = "closed"
    /\ liveHandle' = IF ExpireHandles THEN 0 ELSE liveHandle
    /\ UNCHANGED <<input, origin, selectedHandle, writes, rejectedOldWrite>>

\* The recorder lock covers this last check and the write. Close uses the same
\* lock. An edge that resolved just before Close can still reach this action.
Record(child) ==
    /\ selectedHandle[child] # 0
    /\ LET authorized == ~ValidateBeforeWrite \/ selectedHandle[child] = liveHandle
       IN /\ writes' = IF authorized THEN writes \cup {<<origin[child], input, phase>>} ELSE writes
          /\ rejectedOldWrite' = (rejectedOldWrite \/ (~authorized /\ origin[child] < input))
    /\ selectedHandle' = [selectedHandle EXCEPT ![child] = 0]
    /\ UNCHANGED <<input, phase, liveHandle, origin>>

Next == Reset \/ Close \/ (\E child \in Children: Spawn(child) \/ Resolve(child) \/ Record(child))
Spec == Init /\ [][Next]_vars

OnlyOwnInputWrites == \A write \in writes: write[1] = write[2]
NoWritesAfterClose == \A write \in writes: write[3] = "running"

NoNewHitAfterRejectingOldRoute ==
    ~(rejectedOldWrite /\ phase = "running" /\ <<input, input, "running">> \in writes)

====
