package controller

import (
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	telemetryflowv1alpha1 "github.com/telemetryflow/telemetryflow-operator/api/v1alpha1"
)

// Pure unit test (no envtest/Reconcile): exercises the backend build helpers
// directly so it never hits the cluster-scoped RBAC reconcile path. Verifies the
// native OTLP/gRPC+TLS receiver wiring on the platform backend workload.
func TestReconcileBackendOTLPGrpc(t *testing.T) {
	r := &TelemetryFlowReconciler{}
	tf := &telemetryflowv1alpha1.TelemetryFlow{
		ObjectMeta: metav1.ObjectMeta{Name: "tf", Namespace: "observability"},
	}

	t.Run("buildBackendEnv has secure-default OTLP/gRPC keys", func(t *testing.T) {
		env := r.buildBackendEnv(tf, telemetryflowv1alpha1.BackendSpec{})
		got := map[string]string{}
		for _, e := range env {
			got[e.Name] = e.Value
		}
		want := map[string]string{
			"OTLP_GRPC_ENABLED":  "true",
			"OTLP_GRPC_HOST":     "0.0.0.0",
			"OTLP_GRPC_PORT":     "4317",
			"OTLP_GRPC_INSECURE": "false",
			"OTLP_GRPC_TLS_CERT": "/etc/tfo/tls/otlp-grpc.crt",
			"OTLP_GRPC_TLS_KEY":  "/etc/tfo/tls/otlp-grpc.key",
		}
		for k, v := range want {
			if got[k] != v {
				t.Errorf("env %s = %q, want %q", k, got[k], v)
			}
		}
	})

	t.Run("buildBackendEnv appends CR-provided env after defaults", func(t *testing.T) {
		env := r.buildBackendEnv(tf, telemetryflowv1alpha1.BackendSpec{
			Env: []telemetryflowv1alpha1.EnvVar{{Name: "LOG_LEVEL", Value: "debug"}},
		})
		last := env[len(env)-1]
		if last.Name != "LOG_LEVEL" || last.Value != "debug" {
			t.Errorf("CR env not appended last: got %+v", last)
		}
	})

	t.Run("backend deployment exposes containerPort 4317 and no TLS volume when secret unset", func(t *testing.T) {
		d := r.buildBackendDeployment(tf, telemetryflowv1alpha1.BackendSpec{})
		c := d.Spec.Template.Spec.Containers[0]

		if !hasContainerPort(c.Ports, 4317) {
			t.Error("backend container should expose containerPort 4317")
		}
		if !hasContainerPort(c.Ports, 8080) {
			t.Error("backend container should keep containerPort 8080")
		}
		for _, vol := range d.Spec.Template.Spec.Volumes {
			if vol.Name == "otlp-grpc-tls" {
				t.Error("otlp-grpc-tls volume must be absent when no secret is configured")
			}
		}
		for _, m := range c.VolumeMounts {
			if m.Name == "otlp-grpc-tls" {
				t.Error("otlp-grpc-tls mount must be absent when no secret is configured")
			}
		}
	})

	t.Run("backend deployment mounts TLS cert read-only when secret is set", func(t *testing.T) {
		d := r.buildBackendDeployment(tf, telemetryflowv1alpha1.BackendSpec{
			OTLPGrpcTLSSecretName: "tfo-backend-otlp-grpc-tls",
		})
		c := d.Spec.Template.Spec.Containers[0]

		var vol *corev1.Volume
		for i := range d.Spec.Template.Spec.Volumes {
			if d.Spec.Template.Spec.Volumes[i].Name == "otlp-grpc-tls" {
				vol = &d.Spec.Template.Spec.Volumes[i]
			}
		}
		if vol == nil {
			t.Fatal("otlp-grpc-tls volume should be present when secret is set")
		}
		if vol.Secret == nil || vol.Secret.SecretName != "tfo-backend-otlp-grpc-tls" {
			t.Errorf("volume should reference the configured secret, got %+v", vol.VolumeSource)
		}

		var mount *corev1.VolumeMount
		for i := range c.VolumeMounts {
			if c.VolumeMounts[i].Name == "otlp-grpc-tls" {
				mount = &c.VolumeMounts[i]
			}
		}
		if mount == nil {
			t.Fatal("otlp-grpc-tls mount should be present when secret is set")
		}
		if mount.MountPath != "/etc/tfo/tls" || !mount.ReadOnly {
			t.Errorf("mount should be read-only at /etc/tfo/tls, got %+v", *mount)
		}
	})

	t.Run("backend service exposes OTLP/gRPC port 4317", func(t *testing.T) {
		svc := r.buildBackendService(tf, telemetryflowv1alpha1.BackendSpec{})
		if !hasServicePort(svc.Spec.Ports, 4317) {
			t.Error("backend Service should expose port 4317")
		}
		if !hasServicePort(svc.Spec.Ports, 8080) {
			t.Error("backend Service should keep port 8080")
		}
	})
}

func hasContainerPort(ports []corev1.ContainerPort, p int32) bool {
	for _, cp := range ports {
		if cp.ContainerPort == p {
			return true
		}
	}
	return false
}

func hasServicePort(ports []corev1.ServicePort, p int32) bool {
	for _, sp := range ports {
		if sp.Port == p {
			return true
		}
	}
	return false
}
