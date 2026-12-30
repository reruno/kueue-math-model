---- MODULE MCConcurrentAdmissionQuota ----
EXTENDS ConcurrentAdmissionQuota

KeepQuotaUntilRelease == ~firstReserved
NoSafeReuse == ~(~firstReserved /\ otherReserved)

====
