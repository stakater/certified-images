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

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/e2e-framework/klient/k8s"
	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/approved"
	"github.com/stakater/hardened-images/tests/e2e/internal/cnpg"
	"github.com/stakater/hardened-images/tests/e2e/internal/kube"
)

const cnpgNS = "cnpg-upgrade"

func TestCloudNativePGUpgradeFromUpstream(t *testing.T) {
	factoryImage, err := approved.Image("cloudnative-pg")
	if err != nil {
		t.Fatal(err)
	}
	pgImage := os.Getenv("POSTGRESQL_IMAGE")
	if pgImage == "" {
		t.Fatal("POSTGRESQL_IMAGE must be set (tools.env)")
	}

	f := features.New("SCO's CloudNativePG: upstream 1.30.1 to the factory's build").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			if err := cnpg.Install(ctx, r); err != nil {
				t.Fatalf("installing upstream's 1.30.1: %v", err)
			}
			if err := r.Create(ctx, kube.RestrictedNamespace(cnpgNS)); err != nil {
				t.Fatal(err)
			}
			if err := cnpg.Create(ctx, r, cnpg.Cluster("pg", cnpgNS, pgImage, 2, "app", "app"), 6*time.Minute); err != nil {
				t.Fatalf("the Cluster did not become healthy on upstream's operator: %v", err)
			}
			return ctx
		}).
		Assess("control: on upstream's operator, the pods are bootstrapped by upstream's image", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			imgs, err := cnpg.BootstrapImages(ctx, r, "pg", cnpgNS)
			if err != nil {
				t.Fatal(err)
			}
			for _, img := range imgs {
				if img != cnpg.UpstreamImage {
					t.Fatalf("a pod is bootstrapped by %q, expected upstream's %q", img, cnpg.UpstreamImage)
				}
			}
			p, err := cnpg.Primary(ctx, r, "pg", cnpgNS)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := cnpg.SQL(ctx, r, cnpgNS, p, "app", "create table upgrade (x int); insert into upgrade values (1)"); err != nil {
				t.Fatal(err)
			}
			return ctx
		}).
		Assess("moved to the factory's build, the cluster stays healthy and keeps its data, and its pods run the factory's image", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			op := cnpg.OperatorDeployment()
			if err := r.Get(ctx, op.Name, op.Namespace, op); err != nil {
				t.Fatal(err)
			}
			c := &op.Spec.Template.Spec.Containers[0]
			c.Image = factoryImage
			for i := range c.Env {
				if c.Env[i].Name == "OPERATOR_IMAGE_NAME" {
					c.Env[i].Value = factoryImage
				}
			}
			if err := r.Update(ctx, op); err != nil {
				t.Fatal(err)
			}
			if err := kube.WaitFor(r, op, 5*time.Minute, kube.RolledOut); err != nil {
				t.Fatalf("the factory's operator did not roll out: %v", err)
			}
			err := kube.WaitFor(r, cnpg.Ref("pg", cnpgNS), 8*time.Minute, func(o k8s.Object) bool {
				imgs, err := cnpg.BootstrapImages(ctx, r, "pg", cnpgNS)
				if err != nil || len(imgs) != 2 {
					return false
				}
				for _, img := range imgs {
					if img != factoryImage {
						return false
					}
				}
				return cnpg.Healthy(2)(o)
			})
			if err != nil {
				t.Fatalf("the cluster did not come back healthy with every pod on the factory's image: %v", err)
			}
			p, err := cnpg.Primary(ctx, r, "pg", cnpgNS)
			if err != nil {
				t.Fatal(err)
			}
			if got, err := cnpg.SQL(ctx, r, cnpgNS, p, "app", "select count(*) from upgrade"); err != nil || got != "1" {
				t.Fatalf("after the upgrade the row written before is gone: %q, %v", got, err)
			}
			if _, err := cnpg.SQL(ctx, r, cnpgNS, p, "app", "insert into upgrade values (2)"); err != nil {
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
