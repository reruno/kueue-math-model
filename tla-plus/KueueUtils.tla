------------------------------ MODULE KueueUtils ------------------------------
(***************************************************************************)
(* Generic operators that several specs share. This module has no Kueue    *)
(* behavior. Put an operator here only when a second spec needs it.        *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

\* The sum of f[x] for all x in the finite set S.
RECURSIVE SumOver(_, _)
SumOver(f, S) ==
    IF S = {} THEN 0
    ELSE LET x == CHOOSE y \in S : TRUE
         IN  f[x] + SumOver(f, S \ {x})

\* The smaller and the larger of two numbers.
Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a < b THEN b ELSE a

=============================================================================
