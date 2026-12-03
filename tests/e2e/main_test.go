// Package e2e holds the factory's payload and upgrade tests: several images,
// or several versions of one, against a real cluster (story T.2). The cluster
// is whatever KUBECONFIG points at; the image factory's per-image tests live
// next to each image instead.
package e2e

import (
	"os"
	"testing"

	"sigs.k8s.io/e2e-framework/pkg/env"
	"sigs.k8s.io/e2e-framework/pkg/envconf"
)

var testenv env.Environment

func TestMain(m *testing.M) {
	cfg, err := envconf.NewFromFlags()
	if err != nil {
		panic(err)
	}
	if kc := os.Getenv("KUBECONFIG"); kc != "" {
		cfg.WithKubeconfigFile(kc)
	}
	testenv = env.NewWithConfig(cfg)
	os.Exit(testenv.Run(m))
}
