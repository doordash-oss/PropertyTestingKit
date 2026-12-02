------------------------ MODULE CampaignCancellation ------------------------
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS EngineCount, MaxFailuresPerEngine, Variant
ASSUME /\ EngineCount \in Nat \ {0, 1}
       /\ MaxFailuresPerEngine \in Nat \ {0}
       /\ Variant \in {"drain", "break"}

Engines == 1..EngineCount
StopScopes == {"none", "engine", "campaign"}

\* The group starts with one task per engine and adds no more tasks. Each task
\* can have one input in progress. A returned result can wait in the task group
\* before the coordinator collects it in completion order.
VARIABLES inFlight, failures, scope, returned, cancelled, collected,
          mergedFailures, finished
vars == <<inFlight, failures, scope, returned, cancelled, collected,
          mergedFailures, finished>>

ReturnedEngines == {returned[i] : i \in DOMAIN returned}
CollectedEngines == {collected[i] : i \in DOMAIN collected}
CampaignStopReceived == \E e \in CollectedEngines : scope[e] = "campaign"
CollectionOpen == ~(Variant = "break" /\ CampaignStopReceived)

Init ==
    /\ inFlight = {}
    /\ failures = [e \in Engines |-> 0]
    /\ scope = [e \in Engines |-> "none"]
    /\ returned = <<>>
    /\ cancelled = {}
    /\ collected = <<>>
    /\ mergedFailures = 0
    /\ finished = FALSE

\* The engine checks for cancellation and plugin stops at the loop boundary.
StartInput(e) ==
    /\ e \notin ReturnedEngines \cup cancelled \cup inFlight
    /\ scope[e] = "none"
    /\ inFlight' = inFlight \cup {e}
    /\ UNCHANGED <<failures, scope, returned, cancelled, collected,
                   mergedFailures, finished>>

\* An input in progress can finish after cancellation. A failure record and a
\* plugin stop from one input can both be present in the same engine result.
\* The engine may also exit the input on cancellation with no failure record.
CompleteInput(e, didFail, stopScope) ==
    /\ e \in inFlight
    /\ didFail => failures[e] < MaxFailuresPerEngine
    /\ inFlight' = inFlight \ {e}
    /\ failures' = [failures EXCEPT ![e] = @ + (IF didFail THEN 1 ELSE 0)]
    /\ scope' = [scope EXCEPT ![e] = stopScope]
    /\ UNCHANGED <<returned, cancelled, collected, mergedFailures, finished>>

\* A task returns after a stop, after it observes cancellation, or after it
\* reaches its normal end. At this point its failure count and scope are fixed.
PublishResult(e) ==
    /\ e \notin ReturnedEngines \cup inFlight
    /\ returned' = Append(returned, e)
    /\ UNCHANGED <<inFlight, failures, scope, cancelled, collected,
                   mergedFailures, finished>>

\* The coordinator takes a result from the group. A campaign stop signals all
\* tasks that still run. The update to mergedFailures represents the sum of
\* the results saved so far. Swift computes this sum after the loop.
CollectResult(e) ==
    /\ CollectionOpen
    /\ Len(collected) < Len(returned)
    /\ e = returned[Len(collected) + 1]
    /\ collected' = Append(collected, e)
    /\ mergedFailures' = mergedFailures + failures[e]
    /\ cancelled' = IF scope[e] = "campaign"
                    THEN cancelled \cup (Engines \ ReturnedEngines)
                    ELSE cancelled
    /\ UNCHANGED <<inFlight, failures, scope, returned, finished>>

\* Swift waits for every child when it exits the task group. The old break
\* lets this join finish even if some results never reached the merge.
FinishCampaign ==
    /\ ReturnedEngines = Engines
    /\ CollectedEngines = Engines \/ ~CollectionOpen
    /\ finished' = TRUE
    /\ UNCHANGED <<inFlight, failures, scope, returned, cancelled, collected,
                   mergedFailures>>

Next ==
    IF finished THEN UNCHANGED vars
    ELSE \/ \E e \in Engines :
               \/ StartInput(e)
               \/ \E didFail \in BOOLEAN, stopScope \in StopScopes :
                      CompleteInput(e, didFail, stopScope)
               \/ PublishResult(e)
               \/ CollectResult(e)
         \/ FinishCampaign

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ inFlight \subseteq Engines
    /\ failures \in [Engines -> 0..MaxFailuresPerEngine]
    /\ scope \in [Engines -> StopScopes]
    /\ returned \in Seq(Engines)
    /\ Len(returned) <= EngineCount
    /\ cancelled \subseteq Engines
    /\ collected \in Seq(Engines)
    /\ Len(collected) <= EngineCount
    /\ mergedFailures \in 0..(EngineCount * MaxFailuresPerEngine)
    /\ finished \in BOOLEAN

CollectionFollowsCompletionOrder == collected = SubSeq(returned, 1, Len(collected))
EachResultCollectedAtMostOnce == Len(collected) = Cardinality(CollectedEngines)
CancellationRequiresCampaignStop == cancelled # {} => CampaignStopReceived
CampaignStopCancelsUnreturnedEngines ==
    CampaignStopReceived => (Engines \ ReturnedEngines) \subseteq cancelled

\* Sum the counts from every engine, including engines omitted from collection
\* in the broken variant. The total is independent of result order.
RECURSIVE SumFailures(_)
SumFailures(engines) ==
    IF engines = {} THEN 0
    ELSE LET e == CHOOSE engine \in engines : TRUE
         IN failures[e] + SumFailures(engines \ {e})

ReportedFailuresMatchCollectedResults == mergedFailures = SumFailures(CollectedEngines)
NoFailuresLostAtFinish == finished => mergedFailures = SumFailures(Engines)
EveryEngineCollectedAtFinish == finished => CollectedEngines = Engines
=============================================================================
