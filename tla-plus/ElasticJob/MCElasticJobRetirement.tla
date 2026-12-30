---- MODULE MCElasticJobRetirement ----
EXTENDS ElasticJobRetirement

FinishOnlyWithAdmission == replacement = "admitted"
NoCompletedHandoff == ~originalFinished
NoRestartOnOriginal == ~originalRuns
====
