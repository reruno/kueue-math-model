---- MODULE MCConcurrentAdmissionSiblings ----
EXTENDS ConcurrentAdmissionSiblings

AdmitOnlyWithoutSibling(v) == AdmittedVariants \subseteq {v}
EvictOnlyForBackingVariant(v) == backing = v

NoOneAdmittedAfterBothReserve ==
    ~(phase["first"] = "admitted" /\ phase["second"] = "ready")

NoBackingEviction == evictedFor = "none"
NoSiblingEviction == ~(phase["first"] = "admitted" /\ phase["second"] = "evicted" /\ backing = "first" /\ evictedFor = "none")

====
