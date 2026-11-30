---- MODULE PendingInputs ----
EXTENDS Integers, Sequences

CONSTANTS InitialCapacity, SeedCount, LastID, MaxCapacity, WrapInitialTail, KeepParent

VARIABLES inputRing, parentRing, reference, nextID, running, stopped,
          wroteOutsideRing, sawWrap, sawGrowth
vars == <<inputRing, parentRing, reference, nextID, running, stopped,
          wroteOutsideRing, sawWrap, sawGrowth>>

IDs == 1..LastID
Parents == {0, 1, 2}
Slots == 0..MaxCapacity
Capacities == {InitialCapacity, 2 * InitialCapacity, 4 * InitialCapacity}

Kind(id, parent) == [id |-> id, parent |-> parent]
SeedIDs == [i \in 1..SeedCount |-> i]
SeedParents == [i \in 1..SeedCount |-> 0]
EmptyRun == [observed |-> Kind(0, 0), expected |-> Kind(0, 0), fromScheduler |-> FALSE,
             queuedWhenSelected |-> FALSE]

MakeRing(contents, capacity, wrapTail) ==
    [slots |-> [i \in Slots |-> IF i < Len(contents) THEN contents[i + 1] ELSE 0],
     head |-> 0, tail |-> IF wrapTail THEN Len(contents) % capacity ELSE Len(contents),
     count |-> Len(contents), capacity |-> capacity]

Init ==
    /\ inputRing = MakeRing(SeedIDs, InitialCapacity, WrapInitialTail)
    /\ parentRing = MakeRing(SeedParents, InitialCapacity, TRUE)
    /\ reference = [i \in 1..SeedCount |-> Kind(i, 0)]
    /\ nextID = SeedCount + 1
    /\ running = EmptyRun
    /\ stopped = FALSE
    /\ wroteOutsideRing = FALSE
    /\ sawWrap = FALSE
    /\ sawGrowth = FALSE

RingType(values) == [slots: [Slots -> values], head: Slots, tail: Slots,
                     count: Slots, capacity: Capacities]
EntryType == [id: IDs \cup {0}, parent: Parents]
TypeOK ==
    /\ inputRing \in RingType(IDs \cup {0})
    /\ parentRing \in RingType(Parents)
    /\ \E n \in 0..LastID: DOMAIN reference = 1..n
    /\ \A i \in DOMAIN reference: reference[i] \in EntryType
    /\ nextID \in 1..(LastID + 1)
    /\ running \in [observed: EntryType, expected: EntryType, fromScheduler: BOOLEAN,
                    queuedWhenSelected: BOOLEAN]
    /\ stopped \in BOOLEAN
    /\ wroteOutsideRing \in BOOLEAN
    /\ sawWrap \in BOOLEAN
    /\ sawGrowth \in BOOLEAN

\* A growing ring copies its live elements in read order. A non-growing write
\* uses the stored tail for its first element, before applying the modulo.
ReadRing(ring) == [i \in 1..ring.count |-> ring.slots[(ring.head + i - 1) % ring.capacity]]
WriteBase(ring, n) ==
    IF ring.count + n <= ring.capacity THEN ring
    ELSE LET capacity == CHOOSE c \in Capacities:
                 /\ c >= ring.count + n
                 /\ \A other \in Capacities: other >= ring.count + n => c <= other
         IN MakeRing(ReadRing(ring), capacity, TRUE)

WriteSlot(ring, i) == IF i = 1 THEN ring.tail ELSE (ring.tail + i - 1) % ring.capacity
WriteBatch(ring, values) ==
    LET base == WriteBase(ring, Len(values))
    IN [base EXCEPT
        !.slots = [slot \in Slots |-> IF \E i \in 1..Len(values): WriteSlot(base, i) = slot
            THEN values[CHOOSE i \in 1..Len(values): WriteSlot(base, i) = slot]
            ELSE base.slots[slot]],
        !.tail = (base.tail + Len(values)) % base.capacity,
        !.count = base.count + Len(values)]

Pop(ring) == [ring EXCEPT !.head = (ring.head + 1) % ring.capacity, !.count = ring.count - 1]

\* Plugins append straight inputs with a zero parent, or mutants with the
\* origin of the action that requested the burst.
QueueBatch(n, parent) ==
    /\ ~stopped /\ running # EmptyRun
    /\ nextID + n - 1 <= LastID
    /\ LET added == [i \in 1..n |-> nextID + i - 1]
           actualParent == IF KeepParent THEN parent ELSE 0
           base == WriteBase(inputRing, n)
       IN /\ inputRing' = WriteBatch(inputRing, added)
          /\ parentRing' = WriteBatch(parentRing, [i \in 1..n |-> actualParent])
          /\ reference' = reference \o [i \in 1..n |-> Kind(added[i], parent)]
          /\ wroteOutsideRing' = (wroteOutsideRing \/ base.tail >= base.capacity)
          /\ sawWrap' = (sawWrap \/ base.tail + n >= base.capacity)
          /\ sawGrowth' = (sawGrowth \/ base.capacity > inputRing.capacity)
    /\ nextID' = nextID + n
    /\ UNCHANGED <<running, stopped>>

TakePending ==
    /\ ~stopped /\ running = EmptyRun /\ inputRing.count > 0
    /\ running' = [EmptyRun EXCEPT
          !.observed = Kind(inputRing.slots[inputRing.head], parentRing.slots[parentRing.head]),
          !.expected = Head(reference)]
    /\ inputRing' = Pop(inputRing)
    /\ parentRing' = Pop(parentRing)
    /\ reference' = Tail(reference)
    /\ UNCHANGED <<nextID, stopped, wroteOutsideRing, sawWrap, sawGrowth>>

AskScheduler ==
    /\ ~stopped /\ running = EmptyRun /\ inputRing.count = 0 /\ nextID <= LastID
    /\ running' = [observed |-> Kind(nextID, 0), expected |-> Kind(nextID, 0),
                    fromScheduler |-> TRUE, queuedWhenSelected |-> reference # <<>>]
    /\ nextID' = nextID + 1
    /\ UNCHANGED <<inputRing, parentRing, reference, stopped, wroteOutsideRing, sawWrap, sawGrowth>>

Finish ==
    /\ ~stopped /\ running # EmptyRun
    /\ running' = EmptyRun
    /\ UNCHANGED <<inputRing, parentRing, reference, nextID, stopped, wroteOutsideRing, sawWrap, sawGrowth>>

Stop ==
    /\ ~stopped
    /\ stopped' = TRUE
    /\ UNCHANGED <<inputRing, parentRing, reference, nextID, running, wroteOutsideRing, sawWrap, sawGrowth>>

Next == TakePending \/ AskScheduler \/ Finish \/ Stop \/
    (\E n \in 1..2, parent \in Parents: QueueBatch(n, parent))
Spec == Init /\ [][Next]_vars

NoOutOfBoundsWrite == ~wroteOutsideRing
SameQueueLength == inputRing.count = parentRing.count /\ inputRing.count = Len(reference)
QueueContentsMatch ==
    /\ ReadRing(inputRing) = [i \in 1..Len(reference) |-> reference[i].id]
    /\ ReadRing(parentRing) = [i \in 1..Len(reference) |-> reference[i].parent]
CorrectDelivery == running.observed = running.expected
SchedulerAfterQueue == running.fromScheduler => ~running.queuedWhenSelected
NoWrapGrowthThenSchedule == ~(sawWrap /\ sawGrowth /\ running.fromScheduler)

====
