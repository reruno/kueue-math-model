package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sort"
	"strconv"
)

// event is the part of an audit event (audit.k8s.io/v1) that the converter
// reads.
type event struct {
	Stage     string `json:"stage"`
	Verb      string `json:"verb"`
	ObjectRef struct {
		Resource    string `json:"resource"`
		Namespace   string `json:"namespace"`
		Name        string `json:"name"`
		APIGroup    string `json:"apiGroup"`
		Subresource string `json:"subresource"`
	} `json:"objectRef"`
	ResponseStatus *struct {
		Code int `json:"code"`
	} `json:"responseStatus"`
	ResponseObject json.RawMessage `json:"responseObject"`

	rv uint64
}

type objectMeta struct {
	Name              string            `json:"name"`
	Namespace         string            `json:"namespace"`
	UID               string            `json:"uid"`
	ResourceVersion   string            `json:"resourceVersion"`
	DeletionTimestamp *string           `json:"deletionTimestamp"`
	Finalizers        []string          `json:"finalizers"`
	Labels            map[string]string `json:"labels"`
	Annotations       map[string]string `json:"annotations"`
	OwnerReferences   []struct {
		APIVersion string `json:"apiVersion"`
		Kind       string `json:"kind"`
		Name       string `json:"name"`
		UID        string `json:"uid"`
		Controller *bool  `json:"controller"`
	} `json:"ownerReferences"`
}

type condition struct {
	Type   string `json:"type"`
	Status string `json:"status"`
}

func condTrue(cs []condition, t string) bool {
	for _, c := range cs {
		if c.Type == t {
			return c.Status == "True"
		}
	}
	return false
}

type container struct {
	Resources struct {
		Requests map[string]string `json:"requests"`
	} `json:"resources"`
}

type admissionCheckState struct {
	Name  string `json:"name"`
	State string `json:"state"`
}

type workloadObj struct {
	Metadata objectMeta `json:"metadata"`
	Spec     struct {
		Active    *bool  `json:"active"`
		QueueName string `json:"queueName"`
		PodSets   []struct {
			Name     string `json:"name"`
			Count    int    `json:"count"`
			Template struct {
				Spec struct {
					Containers []container `json:"containers"`
				} `json:"spec"`
			} `json:"template"`
		} `json:"podSets"`
	} `json:"spec"`
	Status struct {
		Conditions      []condition           `json:"conditions"`
		AdmissionChecks []admissionCheckState `json:"admissionChecks"`
		Admission       *struct {
			ClusterQueue      string `json:"clusterQueue"`
			PodSetAssignments []struct {
				Count *int `json:"count"`
			} `json:"podSetAssignments"`
		} `json:"admission"`
	} `json:"status"`
}

type jobObj struct {
	Metadata objectMeta `json:"metadata"`
	Spec     struct {
		Parallelism *int  `json:"parallelism"`
		Suspend     *bool `json:"suspend"`
	} `json:"spec"`
	Status struct {
		Active     int         `json:"active"`
		Conditions []condition `json:"conditions"`
	} `json:"status"`
}

type localQueueObj struct {
	Metadata objectMeta `json:"metadata"`
	Spec     struct {
		ClusterQueue string `json:"clusterQueue"`
	} `json:"spec"`
}

type clusterQueueObj struct {
	Metadata objectMeta `json:"metadata"`
	Spec     struct {
		Cohort         string `json:"cohort"`
		CohortName     string `json:"cohortName"`
		ResourceGroups []struct {
			CoveredResources []string `json:"coveredResources"`
			Flavors          []struct {
				Name      string `json:"name"`
				Resources []struct {
					Name         string `json:"name"`
					NominalQuota string `json:"nominalQuota"`
				} `json:"resources"`
			} `json:"flavors"`
		} `json:"resourceGroups"`
		AdmissionChecks         []string `json:"admissionChecks"`
		AdmissionChecksStrategy *struct {
			AdmissionChecks []struct {
				Name      string   `json:"name"`
				OnFlavors []string `json:"onFlavors"`
			} `json:"admissionChecks"`
		} `json:"admissionChecksStrategy"`
	} `json:"spec"`
}

// readAudit reads one audit log: the log of one API server. It keeps the
// committed writes (stage ResponseComplete, a 2xx code, an object in the
// response) in resourceVersion order. A write that changes nothing gives
// back the old resourceVersion, so the converter keeps only the first
// event of each resourceVersion: it is the commit.
func readAudit(path string) ([]event, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return parseAudit(f)
}

func parseAudit(r io.Reader) ([]event, error) {
	var events []event
	seen := map[uint64]bool{}
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 1<<20), 64<<20)
	for sc.Scan() {
		var e event
		if err := json.Unmarshal(sc.Bytes(), &e); err != nil {
			return nil, fmt.Errorf("audit line: %w", err)
		}
		if e.Stage != "ResponseComplete" || len(e.ResponseObject) == 0 {
			continue
		}
		if e.ResponseStatus != nil && (e.ResponseStatus.Code < 200 || e.ResponseStatus.Code > 299) {
			continue
		}
		switch e.Verb {
		case "create", "update", "patch", "delete":
		default:
			continue
		}
		var m struct {
			Kind     string     `json:"kind"`
			Metadata objectMeta `json:"metadata"`
		}
		if err := json.Unmarshal(e.ResponseObject, &m); err != nil || m.Kind == "Status" {
			continue
		}
		rv, err := strconv.ParseUint(m.Metadata.ResourceVersion, 10, 64)
		if err != nil || seen[rv] {
			continue
		}
		seen[rv] = true
		e.rv = rv
		events = append(events, e)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	sort.SliceStable(events, func(i, j int) bool { return events[i].rv < events[j].rv })
	return events, nil
}
