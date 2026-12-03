// Package approved reads the factory's approved list (ADR-011), so payload and
// upgrade tests run the images products may ship, not tags of their choosing.
package approved

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"

	"sigs.k8s.io/yaml"
)

type list struct {
	Images []struct {
		Name       string              `json:"name"`
		Repository string              `json:"repository"`
		Dmap       map[string][]string `json:"dmap"`
	} `json:"images"`
}

// Image returns the named entry's repository at its approved digest
// ("repo@sha256:..."). If the entry approves several digests it is an error:
// a test must say which one it means.
//
// E2E_IMAGE_<NAME> (upper case, dashes as underscores) overrides it. That is
// only for showing a test fails against a broken image (ADR-010 decision 10).
func Image(name string) (string, error) {
	if v := os.Getenv("E2E_IMAGE_" + strings.ToUpper(strings.ReplaceAll(name, "-", "_"))); v != "" {
		return v, nil
	}
	_, here, _, _ := runtime.Caller(0)
	raw, err := os.ReadFile(filepath.Join(filepath.Dir(here), "..", "..", "..", "..", "approved", "images.yaml"))
	if err != nil {
		return "", err
	}
	var l list
	if err := yaml.Unmarshal(raw, &l); err != nil {
		return "", err
	}
	for _, e := range l.Images {
		if e.Name != name {
			continue
		}
		digests := make([]string, 0, len(e.Dmap))
		for d := range e.Dmap {
			digests = append(digests, d)
		}
		sort.Strings(digests)
		if len(digests) != 1 {
			return "", fmt.Errorf("%s approves %d digests; name the one the test means", name, len(digests))
		}
		return e.Repository + "@" + digests[0], nil
	}
	return "", fmt.Errorf("%s is not on the approved list", name)
}
