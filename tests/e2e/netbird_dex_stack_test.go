package e2e

// Stack: NetBird management, the factory's Dex and PostgreSQL, through
// NetBird's upgrade (story T.2, SA-9846; Jira SA-9828; ADR-010 layer 6).
//
// SCO's NetBird management logs users in through an external OpenID provider
// (Keycloak) and keeps its data in PostgreSQL. Here the provider is the
// factory's Dex (approved list), which can issue a token without a browser
// (password grant), so the test logs in for real: NetBird writes the account
// and the user to PostgreSQL on the first authenticated request.
//
// Requires: on upstream's 0.75.0 a logged-in user gets their account and is
// stored in PostgreSQL; after the move to the factory's 0.84.0, same Deployment
// and database, a new login finds the same user in the same account, and
// PostgreSQL still holds exactly that account.
// Control: a request without a token is refused.

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
	"k8s.io/utils/ptr"
	"sigs.k8s.io/e2e-framework/klient/k8s"
	"sigs.k8s.io/e2e-framework/klient/k8s/resources"
	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/approved"
	"github.com/stakater/hardened-images/tests/e2e/internal/cnpg"
	"github.com/stakater/hardened-images/tests/e2e/internal/kube"
)

const (
	stackNS     = "netbird-dex"
	dexIssuer   = "http://dex." + stackNS + ".svc.cluster.local:5556/dex"
	dexClient   = "netbird"
	dexSecret   = "e2e-test-only-secret"
	dexUser     = "owner@e2e.invalid"
	dexPassword = "password" // the bcrypt hash below is of this word, from Dex's own example configuration
	dexHash     = "$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W"
)

func TestNetBirdWithDexOnPostgreSQLThroughUpgrade(t *testing.T) {
	dexImage, err := approved.Image("dex")
	if err != nil {
		t.Fatal(err)
	}
	factoryNetBird, err := approved.Image("netbird-management")
	if err != nil {
		t.Fatal(err)
	}
	pgImage, ubi := os.Getenv("POSTGRESQL_IMAGE"), os.Getenv("UBI_MINIMAL_IMAGE")
	if pgImage == "" || ubi == "" {
		t.Fatal("POSTGRESQL_IMAGE and UBI_MINIMAL_IMAGE must be set (tools.env)")
	}
	mgmt := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "management", Namespace: stackNS}}

	f := features.New("NetBird management + the factory's Dex + PostgreSQL, through 0.75.0 to the factory's 0.84.0").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			if err := cnpg.Install(ctx, r); err != nil {
				t.Fatalf("installing CloudNativePG: %v", err)
			}
			if err := r.Create(ctx, kube.RestrictedNamespace(stackNS)); err != nil {
				t.Fatal(err)
			}
			if err := cnpg.Create(ctx, r, cnpg.Cluster("netbird-postgres", stackNS, pgImage, 1, "netbird", "netbird"), 6*time.Minute); err != nil {
				t.Fatalf("NetBird's PostgreSQL did not become healthy: %v", err)
			}
			objs := append(dexObjects(dexImage), clientPod(ubi))
			objs = append(objs, netbirdObjects(stackNS, netbirdUpstream, netbirdConfig(map[string]interface{}{
				"HttpConfig": map[string]interface{}{
					"Address": "0.0.0.0:8080", "AuthIssuer": dexIssuer, "AuthAudience": dexClient,
					"AuthKeysLocation": dexIssuer + "/keys", "AuthUserIDClaim": "sub",
				},
			}))...)
			for _, o := range objs {
				if err := r.Create(ctx, o); err != nil {
					t.Fatalf("creating %T: %v", o, err)
				}
			}
			dex := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "dex", Namespace: stackNS}}
			for _, d := range []*appsv1.Deployment{dex, mgmt} {
				if err := kube.WaitFor(r, d, 5*time.Minute, kube.RolledOut); err != nil {
					t.Fatalf("%s did not come up: %v", d.Name, err)
				}
			}
			client := &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "client", Namespace: stackNS}}
			if err := kube.WaitFor(r, client, 2*time.Minute, func(o k8s.Object) bool { return o.(*corev1.Pod).Status.Phase == corev1.PodRunning }); err != nil {
				t.Fatalf("the client pod did not start: %v", err)
			}
			return ctx
		}).
		Assess("control: without a token NetBird refuses", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			code, _ := curl(ctx, t, cfg.Client().Resources(), "-o", "/dev/null", "-w", "%{http_code}", "http://management:8080/api/users")
			if code != "401" {
				t.Fatalf("/api/users without a token answered %s, expected 401", code)
			}
			return ctx
		}).
		Assess("on 0.75.0, a user logged in through Dex gets an account, stored in PostgreSQL", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			id := netbirdMe(ctx, t, r, dexToken(ctx, t, r))
			if a, u := netbirdRows(ctx, t, r); a != "1" || u == "0" {
				t.Fatalf("after the first login PostgreSQL holds %s accounts and %s users, expected 1 and at least 1", a, u)
			}
			return context.WithValue(ctx, userKey{}, id)
		}).
		Assess("moved to the factory's 0.84.0, a new login finds the same user in the same account", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			if err := r.Get(ctx, mgmt.Name, mgmt.Namespace, mgmt); err != nil {
				t.Fatal(err)
			}
			mgmt.Spec.Template.Spec.Containers[0].Image = factoryNetBird
			if err := r.Update(ctx, mgmt); err != nil {
				t.Fatal(err)
			}
			if err := kube.WaitFor(r, mgmt, 6*time.Minute, kube.RolledOut); err != nil {
				t.Fatalf("the factory's 0.84.0 did not come up on 0.75.0's data: %v", err)
			}
			before, _ := ctx.Value(userKey{}).(string)
			if after := netbirdMe(ctx, t, r, dexToken(ctx, t, r)); after != before {
				t.Fatalf("after the upgrade the logged-in user is %q, before it was %q", after, before)
			}
			if a, _ := netbirdRows(ctx, t, r); a != "1" {
				t.Fatalf("after the upgrade PostgreSQL holds %s accounts, expected the same 1", a)
			}
			return ctx
		}).
		Teardown(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			_ = cfg.Client().Resources().Delete(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: stackNS}})
			return ctx
		}).Feature()

	testenv.Test(t, f)
}

type userKey struct{}

// dexObjects: Dex with one client and one user, password grant allowed, memory
// storage, under restricted pod security.
func dexObjects(image string) []k8s.Object {
	config := fmt.Sprintf(`issuer: %s
storage:
  type: memory
web:
  http: 0.0.0.0:5556
telemetry:
  http: 0.0.0.0:5558
enablePasswordDB: true
oauth2:
  passwordConnector: local
  skipApprovalScreen: true
staticClients:
  - id: %s
    name: NetBird
    secret: %s
    redirectURIs: ["http://127.0.0.1/callback"]
staticPasswords:
  - email: %s
    hash: "%s"
    username: owner
    userID: 6b2a7d3e-1c4f-4e8a-9b61-0f2d5c8e7a10
`, dexIssuer, dexClient, dexSecret, dexUser, dexHash)
	labels := map[string]string{"app": "dex"}
	return []k8s.Object{
		&corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: "dex", Namespace: stackNS}, Data: map[string]string{"config.yaml": config}},
		&corev1.Service{ObjectMeta: metav1.ObjectMeta{Name: "dex", Namespace: stackNS},
			Spec: corev1.ServiceSpec{Selector: labels, Ports: []corev1.ServicePort{{Port: 5556, TargetPort: intstr.FromInt32(5556)}}}},
		&appsv1.Deployment{
			ObjectMeta: metav1.ObjectMeta{Name: "dex", Namespace: stackNS},
			Spec: appsv1.DeploymentSpec{
				Replicas: ptr.To(int32(1)),
				Selector: &metav1.LabelSelector{MatchLabels: labels},
				Template: corev1.PodTemplateSpec{
					ObjectMeta: metav1.ObjectMeta{Labels: labels},
					Spec: corev1.PodSpec{
						AutomountServiceAccountToken: ptr.To(false),
						SecurityContext:              restrictedPod(),
						Containers: []corev1.Container{{
							Name: "dex", Image: image, ImagePullPolicy: corev1.PullIfNotPresent,
							Args: []string{"dex", "serve", "/etc/dex/config.yaml"},
							// The password hash is full of "$": no environment expansion.
							Env:             []corev1.EnvVar{{Name: "DEX_EXPAND_ENV", Value: "false"}},
							SecurityContext: restrictedContainer(),
							ReadinessProbe: &corev1.Probe{ProbeHandler: corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{
								Path: "/healthz/ready", Port: intstr.FromInt32(5558)}}, PeriodSeconds: 2},
							VolumeMounts: []corev1.VolumeMount{{Name: "config", MountPath: "/etc/dex", ReadOnly: true}},
						}},
						Volumes: []corev1.Volume{{Name: "config", VolumeSource: corev1.VolumeSource{
							ConfigMap: &corev1.ConfigMapVolumeSource{LocalObjectReference: corev1.LocalObjectReference{Name: "dex"}}}}},
					},
				},
			},
		},
	}
}

// clientPod: UBI minimal (it has curl), waiting, to make requests from inside
// the cluster. The API server's proxy drops the Authorization header.
func clientPod(image string) k8s.Object {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "client", Namespace: stackNS},
		Spec: corev1.PodSpec{
			AutomountServiceAccountToken: ptr.To(false),
			SecurityContext:              restrictedPod(),
			Containers: []corev1.Container{{
				Name: "client", Image: image, ImagePullPolicy: corev1.PullIfNotPresent,
				Command:         []string{"/bin/bash", "-c", "trap 'exit 0' TERM; while :; do sleep 1; done"},
				SecurityContext: restrictedContainer(),
			}},
		},
	}
}

func restrictedPod() *corev1.PodSecurityContext {
	return &corev1.PodSecurityContext{RunAsNonRoot: ptr.To(true), RunAsUser: ptr.To(int64(1000680000)), RunAsGroup: ptr.To(int64(0)),
		SeccompProfile: &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault}}
}

func restrictedContainer() *corev1.SecurityContext {
	return &corev1.SecurityContext{AllowPrivilegeEscalation: ptr.To(false), ReadOnlyRootFilesystem: ptr.To(true),
		Capabilities: &corev1.Capabilities{Drop: []corev1.Capability{"ALL"}}}
}

func curl(ctx context.Context, t *testing.T, r *resources.Resources, args ...string) (string, error) {
	t.Helper()
	return kube.Exec(ctx, r, stackNS, "client", "client", append([]string{"curl", "-s", "-m", "20"}, args...)...)
}

// dexToken logs the user in at Dex with the password grant and returns the
// ID token, whose audience is the client NetBird expects.
func dexToken(ctx context.Context, t *testing.T, r *resources.Resources) string {
	t.Helper()
	out, err := curl(ctx, t, r, "-u", dexClient+":"+dexSecret,
		"--data-urlencode", "grant_type=password", "--data-urlencode", "scope=openid email profile",
		"--data-urlencode", "username="+dexUser, "--data-urlencode", "password="+dexPassword,
		"http://dex:5556/dex/token")
	if err != nil {
		t.Fatalf("asking Dex for a token: %v", err)
	}
	var tok struct {
		IDToken string `json:"id_token"`
	}
	if json.Unmarshal([]byte(out), &tok) != nil || tok.IDToken == "" {
		t.Fatalf("Dex gave no ID token: %s", out)
	}
	return tok.IDToken
}

// netbirdMe calls /api/users/current with the token and returns the user's id.
func netbirdMe(ctx context.Context, t *testing.T, r *resources.Resources, token string) string {
	t.Helper()
	var out string
	var me struct {
		ID string `json:"id"`
	}
	// NetBird fetches Dex's keys on its first request; allow a few tries.
	err := kube.Retry(ctx, time.Minute, func() error {
		o, err := curl(ctx, t, r, "-H", "Authorization: Bearer "+token, "http://management:8080/api/users/current")
		out = o
		if err != nil {
			return err
		}
		if json.Unmarshal([]byte(o), &me) != nil || me.ID == "" {
			return fmt.Errorf("no user in %q", o)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("NetBird did not accept Dex's token: %v (last answer %q)", err, out)
	}
	return me.ID
}

// netbirdRows counts accounts and users in NetBird's PostgreSQL database.
func netbirdRows(ctx context.Context, t *testing.T, r *resources.Resources) (accounts, users string) {
	t.Helper()
	p, err := cnpg.Primary(ctx, r, "netbird-postgres", stackNS)
	if err != nil {
		t.Fatal(err)
	}
	out, err := cnpg.SQL(ctx, r, stackNS, p, "netbird", "select (select count(*) from accounts) || ' ' || (select count(*) from users)")
	if err != nil {
		t.Fatalf("reading NetBird's rows from PostgreSQL: %v", err)
	}
	f := strings.Fields(out)
	if len(f) != 2 {
		t.Fatalf("unexpected answer from PostgreSQL: %q", out)
	}
	return f[0], f[1]
}
