----------------------------- MODULE CorpusReplay -----------------------------
EXTENDS Naturals, Sequences

CONSTANTS MaxSaved, Fault
ASSUME /\ MaxSaved \in Nat \ {0}
       /\ Fault \in {"none", "skipScheduledOverride", "dropSavedSchedule", "replayAsAuto"}

(* A request describes one fuzz call and the state of its corpus before the call. *)
FuzzModes == {"auto", "replace", "extend", "ephemeral"}
Overrides == [regressiononly |-> "replay", refuzzreplace |-> "replace",
              refuzzextend |-> "extend", ephemeral |-> "ephemeral", auto |-> "auto"]
Requests == [callSite : FuzzModes,
             env : DOMAIN Overrides \cup {"unset", "unknown"},
             scheduled : BOOLEAN,
             hasCoverage : BOOLEAN,
             corpus : {"missing", "unreadable", "ready"},
             savedCount : 0..MaxSaved]

VARIABLES request, phase, mode, io, executed, wasRegression
vars == <<request, phase, mode, io, executed, wasRegression>>

Phases == {"resolve", "prepare", "replay", "explore", "done", "blocked"}
Reads == {"exists", "load"}
Entries == [input : 0..MaxSaved, schedule : 0..(MaxSaved + 1), controlled : BOOLEAN]
TypeOK == /\ request \in Requests
          /\ request.corpus # "ready" => request.savedCount = 0
          /\ phase \in Phases
          /\ mode \in FuzzModes \cup {"unresolved", "replay"}
          /\ io \in Seq(Reads \cup {"delete", "save"})
          /\ Len(io) <= 3
          /\ executed \in Seq(Entries)
          /\ Len(executed) <= MaxSaved
          /\ wasRegression \in BOOLEAN

Init == /\ request \in Requests
        /\ request.corpus # "ready" => request.savedCount = 0
        /\ phase = "resolve"
        /\ mode = "unresolved"
        /\ io = <<>>
        /\ executed = <<>>
        /\ wasRegression = FALSE

ExpectedMode == IF request.env \in DOMAIN Overrides THEN Overrides[request.env]
                ELSE request.callSite

(* Use index tokens for saved input and schedule identities. A zero schedule means
   ordinary execution. A zero input represents fresh input during exploration. *)
SavedEntries == [i \in 1..request.savedCount |->
                    [input |-> i,
                     schedule |-> IF request.scheduled THEN i ELSE 0,
                     controlled |-> request.scheduled]]
FreshEntry == [input |-> 0,
               schedule |-> IF request.scheduled THEN MaxSaved + 1 ELSE 0,
               controlled |-> request.scheduled]

(* Resolve the suite override before selecting the plain or scheduled runner.
   The skip mutant reproduces the old scheduled branch that used the call site. *)
Resolve == /\ phase = "resolve"
           /\ mode' = CASE Fault = "skipScheduledOverride" /\ request.scheduled -> request.callSite
                         [] Fault = "replayAsAuto" /\ request.env = "regressiononly" -> "auto"
                         [] OTHER -> ExpectedMode
           /\ phase' = "prepare"
           /\ UNCHANGED <<request, io, executed, wasRegression>>

(* Check coverage and open the corpus. Combine existence and load into one step
   because this model holds the initial corpus fixed until this call uses it. *)
Prepare ==
    LET exists == request.corpus # "missing"
        canReplay == mode = "replay" \/ (mode = "auto" /\ request.corpus = "ready")
    IN /\ phase = "prepare"
       /\ IF mode # "replay" /\ ~request.hasCoverage
          THEN /\ phase' = "blocked"
               /\ UNCHANGED <<io, wasRegression>>
          ELSE /\ io' = CASE mode = "ephemeral" -> <<>>
                          [] ~exists -> <<"exists">>
                          [] mode = "replace" -> <<"exists", "delete">>
                          [] OTHER -> <<"exists", "load">>
               /\ wasRegression' = canReplay
               /\ phase' = IF canReplay THEN "replay" ELSE "explore"
       /\ UNCHANGED <<request, mode, executed>>

(* Run the next saved entry. The drop mutant models a replay that decodes the
   flattened pack but stops passing its schedule extractor to the engine. *)
ReplayEntry ==
    /\ phase = "replay"
    /\ Len(executed) < Len(SavedEntries)
    /\ LET entry == SavedEntries[Len(executed) + 1]
           used == IF Fault = "dropSavedSchedule"
                   THEN [entry EXCEPT !.schedule = 0, !.controlled = FALSE]
                   ELSE entry
       IN executed' = Append(executed, used)
    /\ UNCHANGED <<request, phase, mode, io, wasRegression>>

(* A missing or unreadable corpus has an empty saved sequence. A replay with
   an empty queue completes immediately, including after taking the last seed. *)
FinishReplay == /\ phase = "replay"
                /\ Len(executed) = Len(SavedEntries)
                /\ phase' = "done"
                /\ UNCHANGED <<request, mode, io, executed, wasRegression>>

(* One execution represents the opportunity to explore fresh inputs. The save
   choice represents whether the campaign found entries for the new corpus. *)
Explore == /\ phase = "explore"
           /\ \E hasEntries \in BOOLEAN:
                io' = IF hasEntries /\ mode # "ephemeral" THEN Append(io, "save") ELSE io
           /\ executed' = <<FreshEntry>>
           /\ phase' = "done"
           /\ UNCHANGED <<request, mode, wasRegression>>

Terminal == /\ phase \in {"done", "blocked"}
            /\ UNCHANGED vars

Next == Resolve \/ Prepare \/ ReplayEntry \/ FinishReplay \/ Explore \/ Terminal
Spec == Init /\ [][Next]_vars

(* Check the observations against the original request and corpus, even if a
   fault changes how the runner resolves the mode or executes its inputs. *)
ModeMatchesRequest == phase # "resolve" => mode = ExpectedMode
ForcedReplayReadOnly == request.env = "regressiononly" =>
    \A i \in 1..Len(io): io[i] \in Reads
ForcedReplayIgnoresCoverage == request.env = "regressiononly" => phase # "blocked"
ReplayUsesSavedPrefix == (request.env = "regressiononly" \/ wasRegression) =>
    /\ Len(executed) <= Len(SavedEntries)
    /\ executed = SubSeq(SavedEntries, 1, Len(executed))
ReplayFinishesSavedInputs == (request.env = "regressiononly" \/ wasRegression) /\ phase = "done" =>
    /\ wasRegression
    /\ executed = SavedEntries
EphemeralIgnoresDisk == ExpectedMode = "ephemeral" => io = <<>>

(* Negated reachability checks. Run each as an invariant in its witness config. *)
NoScheduledOverrideWitness ==
    ~(request.scheduled /\ ~request.hasCoverage /\ request.callSite = "replace"
      /\ request.env = "regressiononly" /\ request.savedCount = MaxSaved
      /\ phase = "done" /\ executed = SavedEntries /\ io = <<"exists", "load">>)
NoEmptyReplayWitness ==
    ~(request.scheduled /\ request.callSite = "replace" /\ request.corpus = "missing"
      /\ request.env = "regressiononly" /\ phase = "done" /\ io = <<"exists">> /\ executed = <<>>)
NoReplacementWitness ==
    ~(request.scheduled /\ request.callSite = "replace" /\ request.env = "unset"
      /\ phase = "done" /\ io = <<"exists", "delete", "save">> /\ executed = <<FreshEntry>>)
=============================================================================
