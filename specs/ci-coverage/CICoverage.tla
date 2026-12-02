----------------------------- MODULE CICoverage -----------------------------
EXTENDS Integers

(* Action                 Implementation or design
   FinishQueue / RetryQueue ci.yml: merge_group, changes and ci-gate
   FinishTrustedCheck     candidate design: record a passing lane for exact inputs
   Land                   GitHub queue rule or an authorized main bypass
   FinishPush             ci.yml: push and changes, or queue_tested_push.py: decide
   Publish                release.yml: require-ci and publish-homebrew

   0 is the qualified starting tree. 1 adds a native feature. 2 contains it and
   a Linux-only feature. 3 changes a native validation input without changing
   either feature. Each covers an immutable first-parent tree.

   The core lane uses the complete tree. The native lane's fingerprint covers
   its source, required test policy, toolchain and environment. Equality
   represents exact reuse after all those inputs are identified. A scope with
   unknown dependencies must use the complete integrated tree. Only trusted,
   completed lane executions contribute positive evidence. Packaging proofs
   are assumed ready at publication. *)

CONSTANT Policies

Snapshots == 0..3
Candidates == Snapshots \ {0}
Lanes == {"core", "native"}
Features == {"native-feature", "linux-feature"}
Verdicts == {"pending", "success", "failure", "cancelled", "skipped"}

ASSUME /\ Policies # {}
       /\ Policies \subseteq {"headgreen", "bypass", "exact", "skipped-is-green", "feature-only"}

Included(source) ==
    CASE source = 0 -> {}
      [] source = 1 -> {"native-feature"}
      [] OTHER      -> Features

FeatureLanes(feature) ==
    IF feature = "native-feature" THEN Lanes ELSE {"core"}

Fingerprint(source, lane) ==
    IF lane = "core" THEN source
    ELSE CASE source = 0 -> 0
            [] source \in {1, 2} -> 1
            [] OTHER -> 2

Selected(base, source) ==
    {"core"} \cup {lane \in {"native"} : Fingerprint(base, lane) # Fingerprint(source, lane)}

Tests(source, lanes) == {<<source, lane>> : lane \in lanes}

VARIABLES policy, main, pushBase, tests, queueVerdict, pushGreen, testedOnLanding, published

vars == <<policy, main, pushBase, tests, queueVerdict, pushGreen, testedOnLanding, published>>

Init ==
    /\ policy \in Policies
    /\ main = 0
    /\ pushBase = [source \in Candidates |-> -1]
    /\ tests = Tests(0, Lanes)
    /\ queueVerdict = [source \in Candidates |-> "pending"]
    /\ pushGreen = {}
    /\ testedOnLanding = {}
    /\ published = 0

LandablePush(source) == pushBase[source] # -1

HasMatchingEvidence(source, lane) ==
    \E done \in tests :
        /\ done[2] = lane
        /\ Fingerprint(done[1], lane) = Fingerprint(source, lane)

Complete(source) == \A lane \in Lanes : HasMatchingEvidence(source, lane)

Qualified(source) == queueVerdict[source] = "success" /\ Complete(source)

GitHubGreen(source) == queueVerdict[source] \in {"success", "skipped"}

LandsWithEvidence(source) ==
    (main + 1)..source \subseteq {sha \in Candidates : Qualified(sha)}

Land(source) ==
    /\ source > main
    /\ LET added == (main + 1)..source IN
        /\ CASE policy = "headgreen" ->
                /\ Qualified(source)
                /\ \A sha \in added : queueVerdict[sha] # "pending"
             [] policy = "skipped-is-green" -> \A sha \in added : GitHubGreen(sha)
             [] policy = "exact" -> LandsWithEvidence(source)
             [] OTHER -> TRUE
        /\ testedOnLanding' = testedOnLanding \cup {sha \in added : Qualified(sha)}
    /\ pushBase' = [pushBase EXCEPT ![source] = main]
    /\ main' = source
    /\ UNCHANGED <<policy, tests, queueVerdict, pushGreen, published>>

FinishQueue(base, source, result) ==
    /\ base < source
    /\ queueVerdict[source] = "pending"
    /\ queueVerdict' = [queueVerdict EXCEPT ![source] = result]
    /\ tests' = IF result = "success" THEN tests \cup Tests(source, Selected(base, source)) ELSE tests
    /\ UNCHANGED <<policy, main, pushBase, pushGreen, testedOnLanding, published>>

RetryQueue(source) ==
    /\ source > main
    /\ queueVerdict[source] \in {"failure", "cancelled", "skipped"}
    /\ queueVerdict' = [queueVerdict EXCEPT ![source] = "pending"]
    /\ UNCHANGED <<policy, main, pushBase, tests, pushGreen, testedOnLanding, published>>

FinishTrustedCheck(source, lane) ==
    /\ policy = "exact"
    /\ ~HasMatchingEvidence(source, lane)
    /\ tests' = tests \cup Tests(source, {lane})
    /\ UNCHANGED <<policy, main, pushBase, queueVerdict, pushGreen, testedOnLanding, published>>

FinishPush(source, reuseQueueProof) ==
    /\ LandablePush(source)
    /\ source \notin pushGreen
    /\ reuseQueueProof => \A sha \in (pushBase[source] + 1)..source : queueVerdict[sha] = "success"
    /\ pushGreen' = pushGreen \cup {source}
    /\ tests' = IF reuseQueueProof THEN tests ELSE tests \cup Tests(source, Selected(pushBase[source], source))
    /\ UNCHANGED <<policy, main, pushBase, queueVerdict, testedOnLanding, published>>

FeatureWasTested(feature, lane) ==
    \E done \in tests : done[2] = lane /\ feature \in Included(done[1])

FeaturesTested(source) ==
    \A feature \in Included(source) :
        \A lane \in FeatureLanes(feature) : FeatureWasTested(feature, lane)

Publish(source) ==
    /\ LandablePush(source)
    /\ source > published
    /\ CASE policy = "exact" -> source \in testedOnLanding /\ Complete(source)
         [] policy = "feature-only" -> HasMatchingEvidence(source, "core") /\ FeaturesTested(source)
         [] OTHER -> source \in pushGreen
    /\ published' = source
    /\ UNCHANGED <<policy, main, pushBase, tests, queueVerdict, pushGreen, testedOnLanding>>

Next ==
    \E source \in Candidates :
        \/ Land(source)
        \/ RetryQueue(source)
        \/ \E base \in 0..(source - 1) :
            \E result \in Verdicts \ {"pending"} : FinishQueue(base, source, result)
        \/ \E lane \in Lanes : FinishTrustedCheck(source, lane)
        \/ \E reuse \in BOOLEAN : FinishPush(source, reuse)
        \/ Publish(source)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ policy \in Policies
    /\ main \in Snapshots
    /\ pushBase \in [Candidates -> {-1} \cup Snapshots]
    /\ tests \subseteq Snapshots \X Lanes
    /\ queueVerdict \in [Candidates -> Verdicts]
    /\ pushGreen \subseteq Candidates
    /\ testedOnLanding \subseteq 1..main
    /\ published \in 0..main

EveryLandedSHAHadPassingCoverage == 1..main \subseteq testedOnLanding
EveryPublishedFeatureWasTested == FeaturesTested(published)
EveryPublishedSHAHasMatchingCoverage == Complete(published)

ExactPolicySafety ==
    policy = "exact" =>
        /\ EveryLandedSHAHadPassingCoverage
        /\ EveryPublishedFeatureWasTested
        /\ EveryPublishedSHAHasMatchingCoverage

ExactCandidateCanAdvance ==
    policy = "exact" =>
        \A source \in Candidates :
            /\ (source > main /\ LandsWithEvidence(source) => ENABLED Land(source))
            /\ (LandablePush(source) /\ source > published /\ source \in testedOnLanding
                /\ Complete(source) => ENABLED Publish(source))

=============================================================================
