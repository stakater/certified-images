package e2e

// SCO's own CloudNativePG upgrade (story T.2 steps 0 and 2, SA-9844, SA-9846):
// SCO runs upstream's operator 1.30.1 today; the factory builds 1.30.2. This
// installs upstream's 1.30.1, makes a two-instance cluster on Red Hat's
// hardened PostgreSQL, writes a row, then moves the operator to the factory's
// build (the digest on the approved list, approved/images.yaml) and requires:
// the cluster stays healthy and keeps its data, it takes a new write, and its
// pods end up bootstrapped by the factory's image.
// Control: before the move, the pods are bootstrapped by upstream's image.

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/e2e-framework/klient/decoder"
	"sigs.k8s.io/e2e-framework/klient/k8s/resources"
	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"
	"sigs.k8s.io/yaml"
)

const (
	// Upstream's release manifest for what SCO runs today, pinned by checksum.
	upstreamManifest       = "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.1/cnpg-1.30.1.yaml"
	upstreamManifestSHA256 = "37237f145d8138256ea25ae830f87759255665ff08f8d552fdd8224a5ec032fb"
	upstreamImage          = "ghcr.io/cloudnative-pg/cloudnative-pg:1.30.1"
	operatorNS             = "cnpg-system"
	operator               = "cnpg-controller-manager"
	clusterNS              = "cnpg-upgrade"
)

var clusterGVR = unstructured.Unstructured{Object: map[string]interface{}{
	"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
}}

func TestCloudNativePGUpgradeFromUpstream(t *testing.T) {
	factoryImage := approvedImage(t, "cloudnative-pg")
	pgImage := os.Getenv("POSTGRESQL_IMAGE")
	if pgImage == "" {
		t.Fatal("POSTGRESQL_IMAGE must be set (tools.env)")
	}

	f := features.New("SCO's CloudNativePG: upstream 1.30.1 to the factory's build").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := res(t, cfg)
			manifest := fetchPinned(t, upstreamManifest, upstreamManifestSHA256)
			if err := decoder.DecodeEach(ctx, bytes.NewReader(manifest), decoder.CreateIgnoreAlreadyExists(r)); err != nil {
				t.Fatalf("installing upstream's 1.30.1: %v", err)
			}
			eventually(t, 5*time.Minute, "upstream's operator is available", func() bool { return deploymentAvailable(ctx, r, operatorNS, operator) })
			ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: clusterNS, Labels: map[string]string{
				"pod-security.kubernetes.io/enforce": "restricted"}}}
			if err := r.Create(ctx, ns); err != nil {
				t.Fatal(err)
			}
			// Red Hat's image runs PostgreSQL as user 999, not the 26 the operator assumes.
			cluster := &unstructured.Unstructured{Object: map[string]interface{}{
				"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
				"metadata": map[string]interface{}{"name": "pg", "namespace": clusterNS},
				"spec": map[string]interface{}{
					"instances": int64(2), "imageName": pgImage, "postgresUID": int64(999), "postgresGID": int64(999),
					"storage":   map[string]interface{}{"size": "1Gi"},
					"bootstrap": map[string]interface{}{"initdb": map[string]interface{}{"database": "app", "owner": "app"}},
				},
			}}
			eventually(t, 2*time.Minute, "the webhook accepts the Cluster", func() bool { return r.Create(ctx, cluster) == nil })
			eventually(t, 6*time.Minute, "the Cluster is healthy on upstream's operator", func() bool { return healthy(ctx, r) })
			return ctx
		}).
		Assess("control: on upstream's operator, the pods are bootstrapped by upstream's image", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			for _, img := range bootstrapImages(ctx, t, res(t, cfg)) {
				if img != upstreamImage {
					t.Fatalf("a pod is bootstrapped by %q, expected upstream's %q", img, upstreamImage)
				}
			}
			mustSQL(ctx, t, res(t, cfg), primary(ctx, t, res(t, cfg)), "create table upgrade (x int); insert into upgrade values (1)")
			return ctx
		}).
		Assess("moved to the factory's build, the cluster stays healthy and keeps its data", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := res(t, cfg)
			var d appsv1.Deployment
			if err := r.Get(ctx, operator, operatorNS, &d); err != nil {
				t.Fatal(err)
			}
			c := &d.Spec.Template.Spec.Containers[0]
			c.Image = factoryImage
			for i := range c.Env {
				if c.Env[i].Name == "OPERATOR_IMAGE_NAME" {
					c.Env[i].Value = factoryImage
				}
			}
			if err := r.Update(ctx, &d); err != nil {
				t.Fatal(err)
			}
			eventually(t, 5*time.Minute, "the factory's operator is available", func() bool { return deploymentAvailable(ctx, r, operatorNS, operator) })
			eventually(t, 8*time.Minute, "every pod is bootstrapped by the factory's image", func() bool {
				imgs := bootstrapImages(ctx, t, r)
				if len(imgs) != 2 {
					return false
				}
				for _, img := range imgs {
					if img != factoryImage {
						return false
					}
				}
				return healthy(ctx, r)
			})
			p := primary(ctx, t, r)
			if got := sql(ctx, r, p, "select count(*) from upgrade"); got != "1" {
				t.Fatalf("after the upgrade the row written before is gone: count %q", got)
			}
			mustSQL(ctx, t, r, p, "insert into upgrade values (2)")
			return ctx
		}).
		Teardown(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := res(t, cfg)
			_ = r.Delete(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: clusterNS}})
			return ctx
		}).Feature()

	testenv.Test(t, f)
}

// --- helpers --------------------------------------------------------------

func res(t *testing.T, cfg *envconf.Config) *resources.Resources {
	r, err := resources.New(cfg.Client().RESTConfig())
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func eventually(t *testing.T, timeout time.Duration, what string, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatalf("not within %s: %s", timeout, what)
		}
		time.Sleep(3 * time.Second)
	}
}

// approvedImage reads the approved list (ADR-011) and returns the entry's
// repository at its first approved digest.
func approvedImage(t *testing.T, name string) string {
	raw, err := os.ReadFile(filepath.Join("..", "..", "approved", "images.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var list struct {
		Images []struct {
			Name       string              `json:"name"`
			Repository string              `json:"repository"`
			Dmap       map[string][]string `json:"dmap"`
		} `json:"images"`
	}
	if err := yaml.Unmarshal(raw, &list); err != nil {
		t.Fatal(err)
	}
	for _, e := range list.Images {
		if e.Name == name {
			for digest := range e.Dmap {
				return e.Repository + "@" + digest
			}
		}
	}
	t.Fatalf("%s is not on the approved list", name)
	return ""
}

func fetchPinned(t *testing.T, url, want string) []byte {
	resp, err := http.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(body)
	if got := hex.EncodeToString(sum[:]); got != want {
		t.Fatalf("%s has checksum %s, pinned %s", url, got, want)
	}
	return body
}

func deploymentAvailable(ctx context.Context, r *resources.Resources, ns, name string) bool {
	var d appsv1.Deployment
	if r.Get(ctx, name, ns, &d) != nil {
		return false
	}
	return d.Status.ObservedGeneration >= d.Generation && d.Status.UpdatedReplicas == *d.Spec.Replicas &&
		d.Status.AvailableReplicas == *d.Spec.Replicas && d.Status.Replicas == *d.Spec.Replicas
}

func healthy(ctx context.Context, r *resources.Resources) bool {
	c := clusterGVR.DeepCopy()
	if r.Get(ctx, "pg", clusterNS, c) != nil {
		return false
	}
	phase, _, _ := unstructured.NestedString(c.Object, "status", "phase")
	ready, _, _ := unstructured.NestedInt64(c.Object, "status", "readyInstances")
	return phase == "Cluster in healthy state" && ready == 2
}

func primary(ctx context.Context, t *testing.T, r *resources.Resources) string {
	c := clusterGVR.DeepCopy()
	if err := r.Get(ctx, "pg", clusterNS, c); err != nil {
		t.Fatal(err)
	}
	p, _, _ := unstructured.NestedString(c.Object, "status", "currentPrimary")
	return p
}

func bootstrapImages(ctx context.Context, t *testing.T, r *resources.Resources) []string {
	var pods corev1.PodList
	if err := r.List(ctx, &pods, resources.WithLabelSelector("cnpg.io/cluster=pg,cnpg.io/podRole=instance")); err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, p := range pods.Items {
		if p.Namespace != clusterNS || p.DeletionTimestamp != nil {
			continue
		}
		for _, c := range p.Spec.InitContainers {
			if c.Name == "bootstrap-controller" {
				out = append(out, c.Image)
			}
		}
	}
	return out
}

func sql(ctx context.Context, r *resources.Resources, pod, statement string) string {
	var out, errOut bytes.Buffer
	err := r.ExecInPod(ctx, clusterNS, pod, "postgres", []string{"psql", "-X", "-d", "app", "-tAc", statement}, &out, &errOut)
	if err != nil {
		return fmt.Sprintf("error: %v: %s", err, errOut.String())
	}
	return strings.TrimSpace(out.String())
}

func mustSQL(ctx context.Context, t *testing.T, r *resources.Resources, pod, statement string) {
	t.Helper()
	if out := sql(ctx, r, pod, statement); strings.HasPrefix(out, "error:") {
		t.Fatalf("on %s, %q: %s", pod, statement, out)
	}
}
