#!/usr/bin/env bash
# Slide 11 "Wdrożenie od zera z kodu" / "Czas wdrożenia" / "Czas odtworzenia".
# DESTROYS and recreates the k3s VMs, then redeploys everything from this repo and times each phase.
# The Immich LXC is never touched (prevent_destroy). Run from a machine inside the LAN.
#
# Needs terraform, ansible-playbook, kubectl and helm on the local machine.
#
# Usage: CLOUDFLARED_TOKEN=... tests/measure_rebuild.sh --yes
set -euo pipefail

[[ "${1:-}" == "--yes" ]] || { echo "This destroys the k3s cluster. Re-run with --yes." >&2; exit 1; }
: "${CLOUDFLARED_TOKEN:?set CLOUDFLARED_TOKEN (tunnel token, not stored in git)}"
for tool in terraform ansible-playbook kubectl helm; do
  command -v "$tool" >/dev/null || { echo "missing: $tool" >&2; exit 1; }
done

REPO="$(cd "$(dirname "$0")/.." && pwd)"
# Chart version deployed in the cluster; single source of truth is the CI workflow that renders it.
KPS_VERSION="$(sed -n 's/^ *KPS_CHART_VERSION: *"\([^"]*\)".*/\1/p' "$REPO/.github/workflows/manifests.yml")"
[[ -n "$KPS_VERSION" ]] || { echo "KPS_CHART_VERSION not found in manifests.yml" >&2; exit 1; }
GRAFANA_PASSWORD_FILE="$REPO/ansible/credentials/grafana_admin_password"  # gitignored
[[ -s "$GRAFANA_PASSWORD_FILE" ]] || { echo "missing $GRAFANA_PASSWORD_FILE" >&2; exit 1; }
TF="$REPO/terraform/environments/production"
export KUBECONFIG="$REPO/ansible/.kube/config"
RESULTS="$REPO/tests/results"; mkdir -p "$RESULTS"
NODES=(192.168.1.201 192.168.1.202 192.168.1.203)
declare -A T

phase() {  # phase <name> <command...>
  local name=$1; shift
  local start=$SECONDS
  echo "==> $name"
  "$@"
  T[$name]=$((SECONDS - start))
  echo "    $name: ${T[$name]}s"
}

wait_ssh() {  # SSH up and cloud-init finished (it holds the apt lock on first boot)
  local ssh_opts=(-i ~/.ssh/proxmox_terraform -o BatchMode=yes -o ConnectTimeout=5
                  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
  for ip in "${NODES[@]}"; do
    until nc -z -w 2 "$ip" 22; do sleep 2; done
    until ssh "${ssh_opts[@]}" "ubuntu@$ip" 'cloud-init status --wait >/dev/null; [ $? -ne 1 ]'; do sleep 5; done
  done
}

deploy_manifests() {
  kubectl create secret generic cloudflared-token --from-literal=token="$CLOUDFLARED_TOKEN" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f "$REPO/k8s/manifests/"
  kubectl rollout status deployment/portfolio-deployment --timeout=600s
  kubectl rollout status deployment/cloudflared-deployment --timeout=600s
}

deploy_monitoring() {
  kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n monitoring create secret generic grafana-admin --from-literal=admin-user=admin \
    --from-file=admin-password="$GRAFANA_PASSWORD_FILE" --dry-run=client -o yaml | kubectl apply -f -
  # Grafana's sidecar loads every ConfigMap labelled grafana_dashboard=1.
  kubectl -n monitoring create configmap homelab-overview \
    --from-file="$REPO/k8s/monitoring/dashboards/homelab-overview.json" --dry-run=client -o yaml \
    | kubectl label --local -f - grafana_dashboard=1 -o yaml | kubectl apply -f -
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
  helm upgrade --install kps prometheus-community/kube-prometheus-stack --version "$KPS_VERSION" \
    -n monitoring -f "$REPO/k8s/monitoring/prometheus-values.yml" --wait --timeout 15m
}

TOTAL_START=$SECONDS
phase terraform_destroy terraform -chdir="$TF" destroy -auto-approve -target=proxmox_virtual_environment_vm.k3s
phase terraform_apply   terraform -chdir="$TF" apply -auto-approve
phase vms_boot          wait_ssh
phase ansible_k3s       bash -c "cd '$REPO/ansible' && ansible-playbook playbooks/site.yml"
phase k8s_workloads     deploy_manifests
phase monitoring        deploy_monitoring
T[total_rebuild]=$((SECONDS - TOTAL_START))

{
  echo "{"
  echo "  \"measured_at\": \"$(date -Iseconds)\","
  for k in terraform_destroy terraform_apply vms_boot ansible_k3s k8s_workloads monitoring; do
    echo "  \"${k}_s\": ${T[$k]},"
  done
  echo "  \"total_rebuild_s\": ${T[total_rebuild]}"
  echo "}"
} | tee "$RESULTS/rebuild.json"
# Keep every run: one JSON line per rebuild (before the verification below, which may fail under set -e).
python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))))' \
  "$RESULTS/rebuild.json" >> "$RESULTS/rebuild.jsonl"

echo "==> verifying with the live test suite"
cd "$REPO/tests" && pytest --live live/test_functional.py
