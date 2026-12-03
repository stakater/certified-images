// Package cnpg installs CloudNativePG and runs PostgreSQL clusters for the
// payload and upgrade tests: several images SCO runs keep their data in it.
package cnpg

import (
	"context"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/e2e-framework/klient/k8s"
	"sigs.k8s.io/e2e-framework/klient/k8s/resources"

	"github.com/stakater/hardened-images/tests/e2e/internal/kube"
)

const (
	// Upstream's release manifest for what SCO runs today, pinned by checksum.
	UpstreamManifest = "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.1/cnpg-1.30.1.yaml"
	UpstreamSHA256   = "37237f145d8138256ea25ae830f87759255665ff08f8d552fdd8224a5ec032fb"
	UpstreamImage    = "ghcr.io/cloudnative-pg/cloudnative-pg:1.30.1"
	OperatorNS       = "cnpg-system"
	Operator         = "cnpg-controller-manager"
)

// OperatorDeployment is a reference to the operator's Deployment.
func OperatorDeployment() *appsv1.Deployment {
	return &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: Operator, Namespace: OperatorNS}}
}

// Install installs upstream's 1.30.1 (what SCO runs) and waits for it.
func Install(ctx context.Context, r *resources.Resources) error {
	if err := kube.ApplyPinned(ctx, r, UpstreamManifest, UpstreamSHA256); err != nil {
		return err
	}
	return kube.WaitFor(r, OperatorDeployment(), 5*time.Minute, kube.RolledOut)
}

// Cluster is a PostgreSQL cluster with one database and its owner. Red Hat's
// image runs PostgreSQL as user 999, not the 26 the operator assumes.
func Cluster(name, ns, image string, instances int64, database, owner string) *unstructured.Unstructured {
	return &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
		"metadata": map[string]interface{}{"name": name, "namespace": ns},
		"spec": map[string]interface{}{
			"instances": instances, "imageName": image, "postgresUID": int64(999), "postgresGID": int64(999),
			"storage":   map[string]interface{}{"size": "1Gi"},
			"bootstrap": map[string]interface{}{"initdb": map[string]interface{}{"database": database, "owner": owner}},
		},
	}}
}

// Ref is a reference to a Cluster, for Get and WaitFor.
func Ref(name, ns string) *unstructured.Unstructured {
	u := &unstructured.Unstructured{}
	u.SetAPIVersion("postgresql.cnpg.io/v1")
	u.SetKind("Cluster")
	u.SetName(name)
	u.SetNamespace(ns)
	return u
}

// Healthy is a match for a Cluster in a healthy state with n ready instances.
func Healthy(n int64) func(k8s.Object) bool {
	return func(o k8s.Object) bool {
		u := o.(*unstructured.Unstructured)
		phase, _, _ := unstructured.NestedString(u.Object, "status", "phase")
		ready, _, _ := unstructured.NestedInt64(u.Object, "status", "readyInstances")
		return phase == "Cluster in healthy state" && ready == n
	}
}

// Create creates the Cluster, retrying while the webhook is not ready yet,
// and waits until it is healthy.
func Create(ctx context.Context, r *resources.Resources, c *unstructured.Unstructured, timeout time.Duration) error {
	if err := kube.Retry(ctx, 2*time.Minute, func() error { return r.Create(ctx, c) }); err != nil {
		return err
	}
	n, _, _ := unstructured.NestedInt64(c.Object, "spec", "instances")
	return kube.WaitFor(r, Ref(c.GetName(), c.GetNamespace()), timeout, Healthy(n))
}

// Primary is the name of the cluster's primary pod.
func Primary(ctx context.Context, r *resources.Resources, name, ns string) (string, error) {
	u := Ref(name, ns)
	if err := r.Get(ctx, name, ns, u); err != nil {
		return "", err
	}
	p, _, _ := unstructured.NestedString(u.Object, "status", "currentPrimary")
	return p, nil
}

// SQL runs a statement as the superuser over the pod's own socket.
func SQL(ctx context.Context, r *resources.Resources, ns, pod, database, statement string) (string, error) {
	return kube.Exec(ctx, r, ns, pod, "postgres", "psql", "-X", "-d", database, "-tAc", statement)
}

// BootstrapImages are the images of the bootstrap-controller init containers
// of the cluster's live pods: the operator's own image, copied in.
func BootstrapImages(ctx context.Context, r *resources.Resources, name, ns string) ([]string, error) {
	var pods corev1.PodList
	if err := r.WithNamespace(ns).List(ctx, &pods, resources.WithLabelSelector("cnpg.io/cluster="+name+",cnpg.io/podRole=instance")); err != nil {
		return nil, err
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
	return out, nil
}
