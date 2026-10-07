# Gateway LoadBalancer Setup (OPTIONAL)

Only needed for baremetal or OpenStack clusters where the Gateway API
LoadBalancer Service stays in Pending state because no cloud load-balancer
controller is available. On AWS, GCP, or Azure clusters, the cloud
load-balancer controller provisions an external IP automatically and this
directory can be skipped entirely.

## Files

| File | Purpose |
|------|---------|
| `metallb-config.yaml` | IPAddressPool `maas-pool` with `${METALLB_IP_RANGE}` placeholder + L2Advertisement |
| `route.yaml.tmpl` | Passthrough OpenShift Route with `${MAAS_HOSTNAME}` placeholder |

`scripts/setup-maas.sh` uses these files automatically on non-cloud platforms:
it installs the MetalLB operator, derives `${METALLB_IP_RANGE}` from the first
node IP to render `metallb-config.yaml`, and renders `route.yaml.tmpl` as the
external fallback Route for both MetalLB and non-MetalLB clusters. The Route
hostname defaults to `maas.${CLUSTER_DOMAIN}` and can be overridden with
`--maas-hostname`.

## Manual apply

### Step 1: Configure MetalLB

```bash
export METALLB_IP_RANGE="192.168.1.240-192.168.1.250"
envsubst '${METALLB_IP_RANGE}' < manifests/03-maas-platform/openshift-gateway-setup/metallb-config.yaml | oc apply -f -
```

### Step 2: Create the fallback Route

```bash
export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
export MAAS_HOSTNAME="${MAAS_HOSTNAME:-maas.${CLUSTER_DOMAIN}}"
envsubst '${CLUSTER_DOMAIN} ${MAAS_HOSTNAME}' < manifests/03-maas-platform/openshift-gateway-setup/route.yaml.tmpl | oc apply -f -
```

### Verify

```bash
# LoadBalancer service should have an external IP
oc get svc -n openshift-ingress | grep maas

# Route should be created
oc get route -n openshift-ingress | grep maas
```
