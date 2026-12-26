--------------------------- MODULE PolicyRollout ---------------------------
(* Policy rollout from the Policy Service to the Compliance replicas over a  *)
(* Redis Streams consumer group. One policy is modelled.                     *)
(*                                                                           *)
(* Guarded = FALSE is the original handler in compliance/app/main.py.        *)
(* Guarded = TRUE is the fixed handler.                                      *)
EXTENDS Naturals, Sequences

CONSTANTS Replicas,   \* set of Compliance replicas
          MaxEvents,  \* events the Policy Service may publish
          MaxCrashes, \* crashes (or failed acks) allowed
          Guarded     \* which handler to check

(* --algorithm PolicyRollout
variables
  stream = <<>>,                       \* events, in publish order
  version = 1,                         \* Policy Service's current version
  deleted = FALSE,                     \* Policy Service's soft delete
  delivered = 0,                       \* consumer group's last delivered index
  pending = {},                        \* delivered but not yet acknowledged
  owner = [i \in 1..MaxEvents |-> "none"],
  row = [exists |-> FALSE, version |-> 0, settings |-> 0, active |-> FALSE],
  crashes = 0;

define
  \* The upsert for publish and update events.
  Upsert(r, e) ==
    IF Guarded /\ r.exists /\ (~r.active \/ e.version < r.version)
    THEN r
    ELSE [exists |-> TRUE,
          version |-> IF r.exists /\ r.version > e.version THEN r.version ELSE e.version,
          settings |-> e.version,   \* settings are identified by the version that wrote them
          active |-> TRUE]

  \* Delete events. The original UPDATE does nothing if there is no row yet.
  Retire(r, e) ==
    IF Guarded
    THEN [exists |-> TRUE,
          version |-> IF r.exists /\ r.version > e.version THEN r.version ELSE e.version,
          settings |-> IF r.exists THEN r.settings ELSE e.version,
          active |-> FALSE]
    ELSE IF r.exists THEN [r EXCEPT !.active = FALSE] ELSE r
end define;

fair process Publisher = "publisher"
begin
Publish:
  while Len(stream) < MaxEvents /\ ~deleted do
    either
      if Len(stream) > 0 then version := version + 1; end if;
      stream := Append(stream, [type |-> "upsert", version |-> version]);
    or
      await Len(stream) > 0;
      deleted := TRUE;
      stream := Append(stream, [type |-> "delete", version |-> version]);
    end either;
  end while;
end process;

fair process Replica \in Replicas
variables msg = 0;
begin
Take:
  while TRUE do
    either                             \* XREADGROUP: a new event
      await delivered < Len(stream);
      delivered := delivered + 1;
      msg := delivered;
    or                                 \* XAUTOCLAIM: an idle unacknowledged one
      with i \in {j \in pending : owner[j] = "none"} do
        msg := i;
      end with;
    end either;
    pending := pending \cup {msg};
    owner[msg] := self;
  Apply:
    either
      row := IF stream[msg].type = "delete"
             THEN Retire(row, stream[msg])
             ELSE Upsert(row, stream[msg]);
    or                                 \* crash before the database write
      await crashes < MaxCrashes;
      crashes := crashes + 1;
      owner[msg] := "none";
      goto Take;
    end either;
  Ack:
    either
      pending := pending \ {msg};
      owner[msg] := "none";
    or                                 \* crash after the write, before XACK
      await crashes < MaxCrashes;
      crashes := crashes + 1;
      owner[msg] := "none";
    end either;
  end while;
end process;
end algorithm; *)

\* BEGIN TRANSLATION
VARIABLES pc, stream, version, deleted, delivered, pending, owner, row, 
          crashes

(* define statement *)
Upsert(r, e) ==
  IF Guarded /\ r.exists /\ (~r.active \/ e.version < r.version)
  THEN r
  ELSE [exists |-> TRUE,
        version |-> IF r.exists /\ r.version > e.version THEN r.version ELSE e.version,
        settings |-> e.version,
        active |-> TRUE]


Retire(r, e) ==
  IF Guarded
  THEN [exists |-> TRUE,
        version |-> IF r.exists /\ r.version > e.version THEN r.version ELSE e.version,
        settings |-> IF r.exists THEN r.settings ELSE e.version,
        active |-> FALSE]
  ELSE IF r.exists THEN [r EXCEPT !.active = FALSE] ELSE r

VARIABLE msg

vars == << pc, stream, version, deleted, delivered, pending, owner, row, 
           crashes, msg >>

ProcSet == {"publisher"} \cup (Replicas)

Init == (* Global variables *)
        /\ stream = <<>>
        /\ version = 1
        /\ deleted = FALSE
        /\ delivered = 0
        /\ pending = {}
        /\ owner = [i \in 1..MaxEvents |-> "none"]
        /\ row = [exists |-> FALSE, version |-> 0, settings |-> 0, active |-> FALSE]
        /\ crashes = 0
        (* Process Replica *)
        /\ msg = [self \in Replicas |-> 0]
        /\ pc = [self \in ProcSet |-> CASE self = "publisher" -> "Publish"
                                        [] self \in Replicas -> "Take"]

Publish == /\ pc["publisher"] = "Publish"
           /\ IF Len(stream) < MaxEvents /\ ~deleted
                 THEN /\ \/ /\ IF Len(stream) > 0
                                  THEN /\ version' = version + 1
                                  ELSE /\ TRUE
                                       /\ UNCHANGED version
                            /\ stream' = Append(stream, [type |-> "upsert", version |-> version'])
                            /\ UNCHANGED deleted
                         \/ /\ Len(stream) > 0
                            /\ deleted' = TRUE
                            /\ stream' = Append(stream, [type |-> "delete", version |-> version])
                            /\ UNCHANGED version
                      /\ pc' = [pc EXCEPT !["publisher"] = "Publish"]
                 ELSE /\ pc' = [pc EXCEPT !["publisher"] = "Done"]
                      /\ UNCHANGED << stream, version, deleted >>
           /\ UNCHANGED << delivered, pending, owner, row, crashes, msg >>

Publisher == Publish

Take(self) == /\ pc[self] = "Take"
              /\ \/ /\ delivered < Len(stream)
                    /\ delivered' = delivered + 1
                    /\ msg' = [msg EXCEPT ![self] = delivered']
                 \/ /\ \E i \in {j \in pending : owner[j] = "none"}:
                         msg' = [msg EXCEPT ![self] = i]
                    /\ UNCHANGED delivered
              /\ pending' = (pending \cup {msg'[self]})
              /\ owner' = [owner EXCEPT ![msg'[self]] = self]
              /\ pc' = [pc EXCEPT ![self] = "Apply"]
              /\ UNCHANGED << stream, version, deleted, row, crashes >>

Apply(self) == /\ pc[self] = "Apply"
               /\ \/ /\ row' = (IF stream[msg[self]].type = "delete"
                                THEN Retire(row, stream[msg[self]])
                                ELSE Upsert(row, stream[msg[self]]))
                     /\ pc' = [pc EXCEPT ![self] = "Ack"]
                     /\ UNCHANGED <<owner, crashes>>
                  \/ /\ crashes < MaxCrashes
                     /\ crashes' = crashes + 1
                     /\ owner' = [owner EXCEPT ![msg[self]] = "none"]
                     /\ pc' = [pc EXCEPT ![self] = "Take"]
                     /\ row' = row
               /\ UNCHANGED << stream, version, deleted, delivered, pending, 
                               msg >>

Ack(self) == /\ pc[self] = "Ack"
             /\ \/ /\ pending' = pending \ {msg[self]}
                   /\ owner' = [owner EXCEPT ![msg[self]] = "none"]
                   /\ UNCHANGED crashes
                \/ /\ crashes < MaxCrashes
                   /\ crashes' = crashes + 1
                   /\ owner' = [owner EXCEPT ![msg[self]] = "none"]
                   /\ UNCHANGED pending
             /\ pc' = [pc EXCEPT ![self] = "Take"]
             /\ UNCHANGED << stream, version, deleted, delivered, row, msg >>

Replica(self) == Take(self) \/ Apply(self) \/ Ack(self)

Next == Publisher
           \/ (\E self \in Replicas: Replica(self))

Spec == /\ Init /\ [][Next]_vars
        /\ WF_vars(Publisher)
        /\ \A self \in Replicas : WF_vars(Replica(self))

\* END TRANSLATION

Drained == Len(stream) = MaxEvents /\ delivered = Len(stream) /\ pending = {}
Settled == delivered = Len(stream) /\ pending = {}

\* Safety: once everything published has been acknowledged, Compliance
\* agrees with the Policy Service.
DeletedStaysDeleted == (Settled /\ deleted) => ~row.active
LatestSettings      == (Settled /\ ~deleted /\ Len(stream) > 0)
                         => (row.active /\ row.version = version /\ row.settings = version)

\* Liveness: every published event is eventually acknowledged.
AllAcked == \A i \in 1..MaxEvents : (i <= Len(stream)) ~> (i <= delivered /\ i \notin pending)
=============================================================================
