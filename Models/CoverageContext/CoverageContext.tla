---- MODULE CoverageContext ----
EXTENDS Naturals

\* One parent ends its measurement while one child keeps the inherited handle.
\* The parent can then publish a replacement at the same address. Each switch
\* lets a separate TLC configuration remove one protection from the protocol.
CONSTANTS AtomicLookupRetain, CheckGeneration, ValidateCacheEpoch

\* These IDs distinguish two allocations at one address. They also stand for
\* two distinct generation tags. The child's handle always carries Original.
NoContext == 0
Original == 1
Replacement == 2
ContextIDs == {Original, Replacement}
Routes == ContextIDs \cup {NoContext}

\* Epoch 0 means the cache or lookup has no saved epoch. The initial context
\* has already been published at epoch 1. Teardown and publication add one each.
NoEpoch == 0
Epochs == 1..3

\* ownerPhase tracks the parent. allocation tells which context still occupies
\* the address. cache holds a route and, for a context route, owns a reference.
\* lookup holds the child's in-progress operation and its temporary reference.
VARIABLES ownerPhase, allocation, epoch, cache, lookup
vars == <<ownerPhase, allocation, epoch, cache, lookup>>

OwnerPhases == {"active", "unregistered", "invalidated", "ended",
                 "replacement allocated", "replacement registered", "replacement active"}
LookupPhases == {"idle", "resolving", "checked", "retained", "done", "invalid retain"}

TypeOK ==
    /\ ownerPhase \in OwnerPhases
    /\ allocation \in Routes
    /\ epoch \in Epochs
    /\ cache \in [route : Routes, atEpoch : Epochs \cup {NoEpoch}]
    /\ lookup \in [phase : LookupPhases, atEpoch : Epochs \cup {NoEpoch},
                   afterEnd : BOOLEAN, held : Routes, result : Routes]

OwnerContext ==
    CASE ownerPhase \in {"active", "unregistered", "invalidated"} -> Original
      [] ownerPhase = "ended" -> NoContext
      [] OTHER -> Replacement

RegisteredContext ==
    CASE ownerPhase = "active" -> Original
      [] ownerPhase \in {"replacement registered", "replacement active"} -> Replacement
      [] OTHER -> NoContext

EndCompleted == OwnerContext # Original
EmptyCache == [route |-> NoContext, atEpoch |-> NoEpoch]

Init ==
    /\ ownerPhase = "active"
    /\ allocation = Original
    /\ epoch = 1
    /\ cache = EmptyCache
    /\ lookup = [phase |-> "idle", atEpoch |-> NoEpoch, afterEnd |-> FALSE,
                 held |-> NoContext, result |-> NoContext]

\* Fold the last decrement and free into the action that drops the reference.
\* Only the owner, the thread cache, and the lookup can hold references here.
AllocationAfterRelease(owner, cached, held) ==
    IF allocation \in {owner, cached, held} THEN allocation ELSE NoContext

\* Removal under the registry lock and the epoch increment after unlock are
\* separate steps. A racing cache lookup can still use the old epoch between them.
Unregister ==
    /\ ownerPhase = "active"
    /\ ownerPhase' = "unregistered"
    /\ UNCHANGED <<allocation, epoch, cache, lookup>>

InvalidateAfterUnregister ==
    /\ ownerPhase = "unregistered"
    /\ ownerPhase' = "invalidated"
    /\ epoch' = epoch + 1
    /\ UNCHANGED <<allocation, cache, lookup>>

\* Ending the measurement drops the parent's reference. A cached route or
\* in-flight lookup can keep the allocation alive after the call returns.
ReleaseOwner ==
    /\ ownerPhase = "invalidated"
    /\ ownerPhase' = "ended"
    /\ allocation' = AllocationAfterRelease(NoContext, cache.route, lookup.held)
    /\ UNCHANGED <<epoch, cache, lookup>>

\* Address reuse requires the old allocation to be gone. Publish the new
\* context in the registry before incrementing the epoch, as the C code does.
AllocateReplacement ==
    /\ ownerPhase = "ended"
    /\ allocation = NoContext
    /\ ownerPhase' = "replacement allocated"
    /\ allocation' = Replacement
    /\ UNCHANGED <<epoch, cache, lookup>>

RegisterReplacement ==
    /\ ownerPhase = "replacement allocated"
    /\ ownerPhase' = "replacement registered"
    /\ UNCHANGED <<allocation, epoch, cache, lookup>>

InvalidateAfterRegister ==
    /\ ownerPhase = "replacement registered"
    /\ ownerPhase' = "replacement active"
    /\ epoch' = epoch + 1
    /\ UNCHANGED <<allocation, cache, lookup>>

BetweenLookups == lookup.phase \in {"idle", "done"}

\* The caller takes an epoch snapshot before inspecting the thread cache.
\* afterEnd records when this lookup started for the teardown invariant below.
BeginLookup ==
    /\ BetweenLookups
    /\ lookup' = [phase |-> "resolving", atEpoch |-> epoch, afterEnd |-> EndCompleted,
                  held |-> NoContext, result |-> NoContext]
    /\ UNCHANGED <<ownerPhase, allocation, epoch, cache>>

\* This cache belongs to the one child task. It can also cache a TLS fallback
\* route, which has an epoch but holds no context reference.
CacheHit ==
    /\ cache.atEpoch # NoEpoch
    /\ ~ValidateCacheEpoch \/ cache.atEpoch = lookup.atEpoch

UseCachedRoute ==
    /\ lookup.phase = "resolving"
    /\ CacheHit
    /\ lookup' = [lookup EXCEPT !.phase = "done", !.result = cache.route]
    /\ UNCHANGED <<ownerPhase, allocation, epoch, cache>>

\* Install the new TLS route before dropping the temporary lookup reference.
\* The old TLS reference is also released. The new cache keeps the epoch the
\* lookup originally read, even if teardown ran in the meantime.
CompleteLookup(route) ==
    /\ cache' = [route |-> route, atEpoch |-> lookup.atEpoch]
    /\ lookup' = [lookup EXCEPT !.phase = "done", !.held = NoContext, !.result = route]
    /\ allocation' = AllocationAfterRelease(OwnerContext, route, NoContext)
    /\ UNCHANGED <<ownerPhase, epoch>>

HoldReference(context) ==
    /\ lookup' = [lookup EXCEPT !.phase = "retained", !.held = context]
    /\ UNCHANGED <<ownerPhase, allocation, epoch, cache>>

\* With the registry read lock, membership and retain form one action. The
\* broken config lets teardown run after the membership check succeeds.
CheckRegistration ==
    /\ lookup.phase = "resolving"
    /\ ~CacheHit
    /\ IF RegisteredContext = NoContext THEN CompleteLookup(NoContext)
       ELSE IF AtomicLookupRetain THEN HoldReference(RegisteredContext)
       ELSE /\ lookup' = [lookup EXCEPT !.phase = "checked"]
            /\ UNCHANGED <<ownerPhase, allocation, epoch, cache>>

\* A raw address from a split lookup can point to freed storage by the time
\* the reference-count increment runs. Record that access for TLC to check.
RetainAfterCheck ==
    /\ lookup.phase = "checked"
    /\ IF allocation # NoContext THEN HoldReference(allocation)
       ELSE /\ lookup' = [lookup EXCEPT !.phase = "invalid retain"]
            /\ UNCHANGED <<ownerPhase, allocation, epoch, cache>>

\* The retained reference protects the generation and map reads. A mismatch
\* takes the fallback route and releases the reference to the replacement.
ResolveRetainedContext ==
    /\ lookup.phase = "retained"
    /\ IF ~CheckGeneration \/ lookup.held = Original
       THEN CompleteLookup(lookup.held)
       ELSE CompleteLookup(NoContext)

\* A thread can leave this task between lookups and discard its cached route.
DropCache ==
    /\ BetweenLookups
    /\ cache # EmptyCache
    /\ cache' = EmptyCache
    /\ allocation' = AllocationAfterRelease(OwnerContext, NoContext, lookup.held)
    /\ UNCHANGED <<ownerPhase, epoch, lookup>>

Next ==
    \/ Unregister \/ InvalidateAfterUnregister \/ ReleaseOwner
    \/ AllocateReplacement \/ RegisterReplacement \/ InvalidateAfterRegister
    \/ BeginLookup \/ UseCachedRoute \/ CheckRegistration \/ RetainAfterCheck
    \/ ResolveRetainedContext \/ DropCache

Spec == Init /\ [][Next]_vars

\* Map access through the cache or the lookup needs an allocation. An attempt
\* to increment a refcount at a freed address is also a lifetime violation.
ReferencesProtectAllocation ==
    {OwnerContext, RegisteredContext, cache.route, lookup.held} \ {NoContext}
        \subseteq {allocation}

NoRetainAfterFree == lookup.phase # "invalid retain"

\* A lookup that started before the end can finish on a retained context.
\* A lookup that started after the end must use a different route.
FreshLookupsAvoidEndedContext ==
    (lookup.phase = "done" /\ lookup.afterEnd) => lookup.result # Original

\* The child kept the original task-local handle across address reuse.
InheritedHandleMatchesContext ==
    lookup.phase = "done" => lookup.result \in {Original, NoContext}

====
