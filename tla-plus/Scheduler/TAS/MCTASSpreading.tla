---- MODULE MCTASSpreading ----
EXTENDS TASSpreading

AllowAnyRack(rack) == rack \in Racks
NoSpreadPlacement == ~(secondRack # "none" /\ secondRack # firstRack)
NoColocatedPlacement == ~(secondRack # "none" /\ secondRack = firstRack)

====
