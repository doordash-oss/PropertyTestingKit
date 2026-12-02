---------------------------- MODULE ReplayCompletion ----------------------------
EXTENDS Integers, Sequences

CONSTANT MaxSaved, Fault
ASSUME /\ MaxSaved \in Nat
       /\ Fault \in {"none", "ignoreIncomplete", "countStarted", "hideFailure"}

\* The corpus has a fixed size. `started` counts inputs taken from its queue.
\* Each `results` element records one saved input that finished with a verdict.
\* A test can throw CancellationError after it starts, leaving no verdict.
VARIABLES saved, started, results, phase, cancelRequested, stopReason, report

vars == <<saved, started, results, phase, cancelRequested, stopReason, report>>

Verdicts == {"pass", "fail"}
HasFailure == "fail" \in {results[i] : i \in DOMAIN results}

Init == /\ saved \in 0..MaxSaved
        /\ started = 0
        /\ results = <<>>
        /\ phase = "ready"
        /\ cancelRequested = FALSE
        /\ stopReason = "none"
        /\ report = "none"

\* This is a separate step because taking the last input empties the queue
\* before the test produces a verdict. A stop at that point can be incomplete.
StartInput == /\ phase = "ready"
              /\ ~cancelRequested
              /\ started < saved
              /\ started' = started + 1
              /\ phase' = "testing"
              /\ UNCHANGED <<saved, results, cancelRequested, stopReason, report>>

FinishInput(verdict) == /\ phase = "testing"
                        /\ results' = Append(results, verdict)
                        /\ phase' = "afterInput"
                        /\ UNCHANGED <<saved, started, cancelRequested, stopReason, report>>

\* A cancellation request can arrive during a test. The test can still finish
\* with a verdict, or it can throw CancellationError and leave the input unchecked.
RequestCancellation == /\ phase \in {"ready", "testing", "afterInput"}
                       /\ ~cancelRequested
                       /\ cancelRequested' = TRUE
                       /\ UNCHANGED <<saved, started, results, phase, stopReason, report>>

Stop(reason) == /\ phase' = "stopped"
                /\ stopReason' = reason
                /\ UNCHANGED <<saved, started, results, cancelRequested, report>>

\* Also represents a test that throws CancellationError on its own.
AbortInput == /\ phase = "testing"
              /\ Stop("cancelled")

ObserveCancellation == /\ phase = "ready"
                        /\ cancelRequested
                        /\ started < saved
                        /\ Stop("cancelled")

\* The clock is sampled between iterations, including before the first input.
\* This model allows the time check at any input boundary.
ObserveDeadline == /\ phase = "ready"
                    /\ ~cancelRequested
                    /\ started < saved
                    /\ Stop("deadline")

\* Analysis plugins can stop after a verdict. The built-in stop ends a replay
\* after its last verdict, including when cancellation arrived during that test.
ContinueReplay == /\ phase = "afterInput"
                  /\ started < saved
                  /\ phase' = "ready"
                  /\ UNCHANGED <<saved, started, results, cancelRequested, stopReason, report>>

PluginStop == /\ phase = "afterInput"
              /\ started < saved
              /\ Stop("plugin")

Drain == /\ \/ /\ phase = "afterInput"
               /\ started = saved
            \/ /\ phase = "ready"
               /\ saved = 0
         /\ Stop("drained")

\* The public API reports a saved test failure first. Otherwise it can return
\* normally only after enough tests produced verdicts. Faults change this check.
CompletedForReport == IF Fault = "countStarted" THEN started ELSE Len(results)
Incomplete == /\ Fault # "ignoreIncomplete"
              /\ CompletedForReport < saved

Report == /\ phase = "stopped"
          /\ report' = IF HasFailure /\ Fault # "hideFailure" THEN "failed"
                        ELSE IF Incomplete THEN "incomplete"
                        ELSE IF HasFailure THEN "failed" ELSE "verified"
          /\ phase' = "reported"
          /\ UNCHANGED <<saved, started, results, cancelRequested, stopReason>>

Next == \/ StartInput
        \/ RequestCancellation
        \/ \E verdict \in Verdicts : FinishInput(verdict)
        \/ AbortInput
        \/ ObserveCancellation
        \/ ObserveDeadline
        \/ ContinueReplay
        \/ PluginStop
        \/ Drain
        \/ Report
        \/ /\ phase = "reported"
           /\ UNCHANGED vars

Spec == Init /\ [][Next]_vars

TypeOK == /\ saved \in 0..MaxSaved
          /\ started \in 0..MaxSaved
          /\ results \in UNION {[1..size -> Verdicts] : size \in 0..MaxSaved}
          /\ phase \in {"ready", "testing", "afterInput", "stopped", "reported"}
          /\ cancelRequested \in BOOLEAN
          /\ stopReason \in {"none", "drained", "deadline", "cancelled", "plugin"}
          /\ report \in {"none", "verified", "failed", "incomplete"}

\* Use the verdict history for checks, even if the reporter uses a bad count.
SavedPrefix == Len(results) <= started /\ started <= saved
DrainRequiresEveryVerdict == stopReason = "drained" => Len(results) = saved
VerificationRequiresEveryVerdict == report = "verified" => Len(results) = saved
ConfirmedFailureReported == phase = "reported" => (report = "failed" <=> HasFailure)
IncompleteWithoutFailureReported ==
    phase = "reported" /\ Len(results) < saved /\ ~HasFailure => report = "incomplete"
FinishedWithoutFailureSucceeds ==
    phase = "reported" /\ Len(results) = saved /\ ~HasFailure => report = "verified"

\* Each witness fails when TLC reaches the intended outcome.
NoDeadlinePrefixWitness ==
    ~(stopReason = "deadline" /\ Len(results) > 0 /\ report = "incomplete")
NoFinalInputAfterCancellationWitness ==
    ~(cancelRequested /\ saved > 0 /\ report = "verified")
NoEmptyReplayWitness == ~(saved = 0 /\ report = "verified")

================================================================================
