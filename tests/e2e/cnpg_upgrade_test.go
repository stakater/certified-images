package e2e

// SCO's own CloudNativePG upgrade (story T.2, SA-9846; ADR-010 decision 10).
// SCO runs upstream's operator 1.30.1 today; the factory builds 1.30.2. This
// installs upstream's 1.30.1, makes a two-instance cluster on Red Hat's
// hardened PostgreSQL, writes a row, then moves the operator to the factory's
// build (the digest on the approved list) and requires: the cluster stays
// healthy and keeps its data, it takes a new write, and its pods end up
// bootstrapped by the factory's image.
// Control: before the move, the pods are bootstrapped by upstream's image.

import (
	"context"
	"os"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/e2e-framework/klient/k8s"
	"sigs.k8s.io/e2e-framework/klient/k8s/resources"
	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/approved"
	"github.com/stakater/hardened-images/tests/e2e/internal/kube"
)

const (
	// Upstream's release manifest for what SCO runs today, pinned by checksum.
	cnpgUpstreamManifest = "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.1/cnpg-1.30.1.yaml"
	cnpgUpstreamSHA256   = "37237f145d8138256ea25ae830f87759255665ff08f8d552fdd8224a5ec032fb"
	cnpgUpstreamImage    = "ghcr.io/cloudnative-pg/cloudnative-pg:1.30.1"
	cnpgOperatorNS       = "cnpg-system"
	cnpgOperator         = "cnpg-controller-manager"
	cnpgNS               = "cnpg-upgrade"
)

func TestCloudNativePGUpgradeFromUpstream(t *testing.T) {
	factoryImage, err := approved.Image("cloudnative-pg")
	if err != nil {
		t.Fatal(err)
	}
	pgImage := os.Getenv("POSTGRESQL_IMAGE")
	if pgImage == "" {
		t.Fatal("POSTGRESQL_IMAGE must be set (tools.env)")
	}
	operatorDeployment := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: cnpgOperator, Namespace: cnpgOperatorNS}}

	f := features.New("SCO's CloudNativePG: upstream 1.30.1 to the factory's build").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			if err := kube.ApplyPinned(ctx, r, cnpgUpstreamManifest, cnpgUpstreamSHA256); err != nil {
				t.Fatalf("installing upstream's 1.30.1: %v", err)
			}
			if err := kube.WaitFor(r, operatorDeployment, 5*time.Minute, kube.RolledOut); err != nil {
				t.Fatalf("upstream's operator did not come up: %v", err)
			}
			ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: cnpgNS,
				Labels: map[string]string{"pod-security.kubernetes.io/enforce": "restricted"}}}
			if err := r.Create(ctx, ns); err != nil {
				t.Fatal(err)
			}
			// The webhook may need a moment after the operator is up.
			if err := kube.Retry(ctx, 2*time.Minute, func() error { return r.Create(ctx, cnpgCluster(pgImage)) }); err != nil {
				t.Fatalf("the Cluster was not accepted: %v", err)
			}
			if err := kube.WaitFor(r, cnpgClusterRef(), 6*time.Minute, cnpgHealthy); err != nil {
				t.Fatalf("the Cluster did not become healthy on upstream's operator: %v", err)
			}
			return ctx
		}).
		Assess("control: on upstream's operator, the pods are bootstrapped by upstream's image", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			for _, img := range cnpgBootstrapImages(ctx, t, r) {
				if img != cnpgUpstreamImage {
					t.Fatalf("a pod is bootstrapped by %q, expected upstream's %q", img, cnpgUpstreamImage)
				}
			}
			if _, err := cnpgSQL(ctx, r, cnpgPrimary(ctx, t, r), "create table upgrade (x int); insert into upgrade values (1)"); err != nil {
				t.Fatal(err)
			}
			return ctx
		}).
		Assess("moved to the factory's build, the cluster stays healthy and keeps its data, and its pods run the factory's image", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			if err := r.Get(ctx, cnpgOperator, cnpgOperatorNS, operatorDeployment); err != nil {
				t.Fatal(err)
			}
			c := &operatorDeployment.Spec.Template.Spec.Containers[0]
			c.Image = factoryImage
			for i := range c.Env {
				if c.Env[i].Name == "OPERATOR_IMAGE_NAME" {
					c.Env[i].Value = factoryImage
				}
			}
			if err := r.Update(ctx, operatorDeployment); err != nil {
				t.Fatal(err)
			}
			if err := kube.WaitFor(r, operatorDeployment, 5*time.Minute, kube.RolledOut); err != nil {
				t.Fatalf("the factory's operator did not roll out: %v", err)
			}
			err := kube.WaitFor(r, cnpgClusterRef(), 8*time.Minute, func(o k8s.Object) bool {
				imgs := cnpgBootstrapImages(ctx, t, r)
				if len(imgs) != 2 {
					return false
				}
				for _, img := range imgs {
					if img != factoryImage {
						return false
					}
				}
				return cnpgHealthy(o)
			})
			if err != nil {
				t.Fatalf("the cluster did not come back healthy with every pod on the factory's image: %v", err)
			}
			p := cnpgPrimary(ctx, t, r)
			if got, err := cnpgSQL(ctx, r, p, "select count(*) from upgrade"); err != nil || got != "1" {
				t.Fatalf("after the upgrade the row written before is gone: %q, %v", got, err)
			}
			if _, err := cnpgSQL(ctx, r, p, "insert into upgrade values (2)"); err != nil {
				t.Fatalf("after the upgrade the primary takes no write: %v", err)
			}
			return ctx
		}).
		Teardown(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			_ = cfg.Client().Resources().Delete(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: cnpgNS}})
			return ctx
		}).Feature()

	testenv.Test(t, f)
}

// --- CloudNativePG helpers -------------------------------------------------

// Red Hat's image runs PostgreSQL as user 999, not the 26 the operator assumes.
func cnpgCluster(pgImage string) *unstructured.Unstructured {
	return &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
		"metadata": map[string]interface{}{"name": "pg", "namespace": cnpgNS},
		"spec": map[string]interface{}{
			"instances": int64(2), "imageName": pgImage, "postgresUID": int64(999), "postgresGID": int64(999),
			"storage":   map[string]interface{}{"size": "1Gi"},
			"bootstrap": map[string]interface{}{"initdb": map[string]interface{}{"database": "app", "owner": "app"}},
		},
	}}
}

func cnpgClusterRef() *unstructured.Unstructured {
	u := &unstructured.Unstructured{}
	u.SetAPIVersion("postgresql.cnpg.io/v1")
	u.SetKind("Cluster")
	u.SetName("pg")
	u.SetNamespace(cnpgNS)
	return u
}

func cnpgHealthy(o k8s.Object) bool {
	u := o.(*unstructured.Unstructured)
	phase, _, _ := unstructured.NestedString(u.Object, "status", "phase")
	ready, _, _ := unstructured.NestedInt64(u.Object, "status", "readyInstances")
	return phase == "Cluster in healthy state" && ready == 2
}

func cnpgPrimary(ctx context.Context, t *testing.T, r *resources.Resources) string {
	u := cnpgClusterRef()
	if err := r.Get(ctx, "pg", cnpgNS, u); err != nil {
		t.Fatal(err)
	}
	p, _, _ := unstructured.NestedString(u.Object, "status", "currentPrimary")
	return p
}

func cnpgBootstrapImages(ctx context.Context, t *testing.T, r *resources.Resources) []string {
	var pods corev1.PodList
	if err := r.WithNamespace(cnpgNS).List(ctx, &pods, resources.WithLabelSelector("cnpg.io/cluster=pg,cnpg.io/podRole=instance")); err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, p := range pods.Items {
		if p.DeletionTimestamp != nil {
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

func cnpgSQL(ctx context.Context, r *resources.Resources, pod, statement string) (string, error) {
	return kube.Exec(ctx, r, cnpgNS, pod, "postgres", "psql", "-X", "-d", "app", "-tAc", statement)
}
