# Puts the configurations (one on each input line) in groups of about n
# (make ci-matrix). The groups take the configurations in turn, so that
# the slower configurations of one subsystem go to different groups. Each
# group is one CI job of the matrix, with JOBS=4 for the pool.
NF { c[++m] = $0 }
END {
	if (!m)
		exit
	g = int((m + n - 1) / n)
	for (i = 1; i <= m; i++) {
		k = (i - 1) % g
		l[k] = l[k] (l[k] == "" ? "" : " ") c[i]
	}
	for (k = 0; k < g; k++)
		printf "{\"name\":\"broken-witness-finding-%d\",\"cfgs\":\"%s\",\"jobs\":4}\n", k + 1, l[k]
}
