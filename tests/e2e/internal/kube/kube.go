// Package kube holds what the factory's payload and upgrade tests share:
// waiting with the framework's wait and conditions, applying pinned manifests,
// and running a command in a pod.
package kube

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/e2e-framework/klient/decoder"
	"sigs.k8s.io/e2e-framework/klient/k8s"
	"sigs.k8s.io/e2e-framework/klient/k8s/resources"
	"sigs.k8s.io/e2e-framework/klient/wait"
	"sigs.k8s.io/e2e-framework/klient/wait/conditions"
)

// WaitFor waits until obj matches, polling every 3 seconds.
func WaitFor(r *resources.Resources, obj k8s.Object, timeout time.Duration, match func(k8s.Object) bool) error {
	return wait.For(conditions.New(r).ResourceMatch(obj, match), wait.WithTimeout(timeout), wait.WithInterval(3*time.Second))
}

// RestrictedNamespace is a namespace that enforces restricted pod security, as
// every test namespace does (ADR-010).
func RestrictedNamespace(name string) *corev1.Namespace {
	return &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name,
		Labels: map[string]string{"pod-security.kubernetes.io/enforce": "restricted"}}}
}

// Retry calls try until it returns nil, every 3 seconds, with the framework's
// wait. For an action that may be refused for a while (a webhook not ready).
func Retry(ctx context.Context, timeout time.Duration, try func() error) error {
	var last error
	err := wait.For(func(context.Context) (bool, error) {
		last = try()
		return last == nil, nil
	}, wait.WithTimeout(timeout), wait.WithInterval(3*time.Second), wait.WithContext(ctx))
	if err != nil && last != nil {
		return fmt.Errorf("%w: last error: %v", err, last)
	}
	return err
}

// RolledOut is a match for a Deployment whose newest spec runs on every
// replica, and all are available. The framework's DeploymentAvailable alone
// stays true while the old pod still runs.
func RolledOut(o k8s.Object) bool {
	d := o.(*appsv1.Deployment)
	want := int32(1)
	if d.Spec.Replicas != nil {
		want = *d.Spec.Replicas
	}
	s := d.Status
	return s.ObservedGeneration >= d.Generation && s.UpdatedReplicas == want && s.AvailableReplicas == want && s.Replicas == want
}

// ApplyPinned downloads a manifest, refuses it unless its sha256 is the pinned
// one, and creates what it holds.
func ApplyPinned(ctx context.Context, r *resources.Resources, url, sha string) error {
	resp, err := http.Get(url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	sum := sha256.Sum256(body)
	if got := hex.EncodeToString(sum[:]); got != sha {
		return fmt.Errorf("%s has sha256 %s, pinned %s", url, got, sha)
	}
	return decoder.DecodeEach(ctx, bytes.NewReader(body), decoder.CreateIgnoreAlreadyExists(r))
}

// Exec runs a command in a pod's container and returns its trimmed output.
func Exec(ctx context.Context, r *resources.Resources, ns, pod, container string, cmd ...string) (string, error) {
	var out, errOut bytes.Buffer
	if err := r.ExecInPod(ctx, ns, pod, container, cmd, &out, &errOut); err != nil {
		return "", fmt.Errorf("%v: %s", err, strings.TrimSpace(errOut.String()))
	}
	return strings.TrimSpace(out.String()), nil
}
