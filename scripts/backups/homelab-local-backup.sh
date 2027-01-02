#!/usr/bin/env bash

set -euo pipefail
umask 077

namespaces=(immich paperless obsidianls home-assistant)
snapshot_class=ceph-block
sender_image=python:3.12-alpine
backup_volume="/Volumes/Homelab Backups"
default_backup_root="$backup_volume/backups"
backup_root=${1:-"$default_backup_root"}
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOF'
Usage: bash scripts/backups/homelab-local-backup.sh [backup-directory]

Creates an on-demand local archive of every Bound PVC in the Immich,
Paperless, Obsidian, and Home Assistant namespaces. A temporary TLS receiver
on this Mac accepts uploads directly over the LAN; bulk data does not pass
through the Kubernetes API server or Backblaze. The Mac LAN address is detected
automatically; HOMELAB_BACKUP_LAN_IP is only an override if detection fails.
EOF
}

if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -gt 1 ]]; then
  usage >&2
  exit 2
fi

for command_name in kubectl zstd openssl python3 diskutil mount route ipconfig; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    printf 'Missing required command: %s\n' "$command_name" >&2
    exit 1
  fi
done

case "$backup_root" in
  "$default_backup_root"|"$default_backup_root"/*)
    if ! mount | grep -Fq "on $backup_volume ("; then
      printf 'The encrypted Homelab Backups drive is not mounted at %s.\n' "$backup_volume" >&2
      exit 1
    fi
    if ! diskutil info "$backup_volume" | grep -Eq '^[[:space:]]*FileVault:[[:space:]]+Yes$'; then
      printf 'Refusing to write to %s because APFS encryption was not confirmed.\n' "$backup_volume" >&2
      exit 1
    fi
    ;;
esac

context=$(kubectl config current-context)
api_server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
api_host=${api_server#*://}
api_host=${api_host%%:*}

receiver_host=${HOMELAB_BACKUP_LAN_IP:-}
if [[ -z $receiver_host ]]; then
  route_interface=$(route -n get "$api_host" 2>/dev/null | awk '/interface:/{print $2}')
  if [[ -n $route_interface ]]; then
    receiver_host=$(ipconfig getifaddr "$route_interface" 2>/dev/null || true)
  fi
fi
if [[ -z $receiver_host ]]; then
  printf "Could not determine this Mac's LAN IP. Set HOMELAB_BACKUP_LAN_IP and retry.\n" >&2
  exit 1
fi
if ! python3 -c 'import ipaddress,sys; assert ipaddress.ip_address(sys.argv[1]).version == 4' "$receiver_host"; then
  printf 'The receiver address must be an IPv4 address reachable from the cluster: %s\n' "$receiver_host" >&2
  exit 1
fi

kubectl get volumesnapshotclass "$snapshot_class" >/dev/null

declare -a pvc_targets=()
for namespace in "${namespaces[@]}"; do
  kubectl get namespace "$namespace" >/dev/null
  pvc_rows=$(kubectl -n "$namespace" get pvc -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\t"}{.spec.storageClassName}{"\t"}{.spec.resources.requests.storage}{"\n"}{end}')
  if [[ -z $pvc_rows ]]; then
    printf 'No PVCs found in namespace %s.\n' "$namespace" >&2
    exit 1
  fi

  while IFS=$'\t' read -r pvc_name pvc_phase pvc_storage_class pvc_size; do
    [[ -n $pvc_name ]] || continue
    if [[ $pvc_phase != "Bound" ]]; then
      printf 'PVC %s/%s is %s, not Bound; refusing a partial backup.\n' "$namespace" "$pvc_name" "$pvc_phase" >&2
      exit 1
    fi
    if [[ $pvc_storage_class != "$snapshot_class" ]]; then
      printf 'PVC %s/%s uses StorageClass %s; this script only supports %s CSI snapshots.\n' \
        "$namespace" "$pvc_name" "$pvc_storage_class" "$snapshot_class" >&2
      exit 1
    fi
    pvc_targets+=("$namespace|$pvc_name|$pvc_size")
  done <<< "$pvc_rows"
done

pvc_count=${#pvc_targets[@]}
if [[ $pvc_count -eq 0 ]]; then
  printf 'No PVCs found in the selected namespaces.\n' >&2
  exit 1
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
run_id="$(date -u +%Y%m%d-%H%M%S)-$$"
backup_dir="$backup_root/homelab-$stamp"
if [[ -e $backup_dir ]]; then
  printf 'Backup directory already exists: %s\n' "$backup_dir" >&2
  exit 1
fi

printf 'On-demand local PVC backup\n'
printf '  Kubernetes context: %s\n' "$context"
printf '  Namespaces:         %s\n' "${namespaces[*]}"
printf '  PVC count:          %s\n' "$pvc_count"
printf '  Destination:        %s\n' "$backup_dir"
printf '  Mac receiver IP:    %s\n' "$receiver_host"
printf '  Free space:         %s\n' "$(df -h "$backup_volume" | tail -n 1 | awk '{print $4}')"
printf '\nPVCs to capture:\n'
for ((index = 0; index < pvc_count; index++)); do
  IFS='|' read -r namespace pvc_name pvc_size <<< "${pvc_targets[$index]}"
  printf '  %s/%s (%s)\n' "$namespace" "$pvc_name" "$pvc_size"
done
cat <<'EOF'

Each PVC is captured sequentially from a Ceph CSI snapshot. Applications stay
online; snapshots are point-in-time per PVC, not an atomic snapshot across all
PVCs. A database write or upload during the run can make related PVCs differ
slightly. Archives are full copies; media files may not compress much.

The script starts a short-lived TLS receiver bound only to the Mac LAN IP above.
If macOS asks, allow incoming connections for Python on the private network.
The receiver uses a random per-run token and writes directly to the mounted
Homelab Backups drive. No backup data passes through Backblaze.
EOF

if [[ ! -t 0 ]]; then
  printf 'Run this script from an interactive terminal to confirm the cluster operations.\n' >&2
  exit 1
fi
read -r -p 'Start the temporary TLS receiver and create temporary Kubernetes resources? [y/N] ' answer
if [[ $answer != "y" && $answer != "Y" ]]; then
  printf 'Cancelled.\n'
  exit 1
fi

mkdir -p "$backup_dir"
printf 'Created UTC: %s\nKubernetes context: %s\nNamespaces: %s\nPVC count: %s\nMac LAN IP: %s\n\n' \
  "$stamp" "$context" "${namespaces[*]}" "$pvc_count" "$receiver_host" > "$backup_dir/backup-info.txt"
printf 'namespace\tpvc\trequested-size\tarchive\n' >> "$backup_dir/backup-info.txt"

token_file="$backup_dir/.receiver-token"
manifest_file="$backup_dir/.receiver-allowlist"
ready_file="$backup_dir/.receiver-port"
certificate_file="$backup_dir/.receiver.crt"
private_key_file="$backup_dir/.receiver.key"
receiver_log="$backup_dir/receiver.log"
receiver_pid=
receiver_port=
partial_file=
active_namespace=
active_snapshot=
active_clone_pvc=
active_export_pod=
probe_pod=
snapshot_created=false
clone_created=false
export_pod_created=false
probe_pod_created=false
declare -a created_configmaps=()

cleanup_current() {
  if [[ $export_pod_created == true ]]; then
    if kubectl -n "$active_namespace" delete "pod/$active_export_pod" --ignore-not-found --wait=true --timeout=5m >/dev/null; then
      export_pod_created=false
    else
      printf 'Warning: could not remove temporary pod %s/%s\n' "$active_namespace" "$active_export_pod" >&2
    fi
  fi

  if [[ $clone_created == true ]]; then
    if kubectl -n "$active_namespace" delete "pvc/$active_clone_pvc" --ignore-not-found --wait=true --timeout=15m >/dev/null; then
      clone_created=false
    else
      printf 'Warning: could not remove temporary PVC %s/%s; leaving its source snapshot in place.\n' "$active_namespace" "$active_clone_pvc" >&2
    fi
  fi

  if [[ $snapshot_created == true && $clone_created == false ]]; then
    if kubectl -n "$active_namespace" delete "volumesnapshot/$active_snapshot" --ignore-not-found --wait=true --timeout=15m >/dev/null; then
      snapshot_created=false
    else
      printf 'Warning: could not remove temporary VolumeSnapshot %s/%s\n' "$active_namespace" "$active_snapshot" >&2
    fi
  fi
}

stop_receiver() {
  if [[ -n $receiver_pid ]]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
    receiver_pid=
  fi
}

cleanup_on_exit() {
  local exit_code=$?
  trap - EXIT

  if [[ $probe_pod_created == true ]]; then
    kubectl -n immich delete "pod/$probe_pod" --ignore-not-found --wait=true --timeout=5m >/dev/null 2>&1 || true
    probe_pod_created=false
  fi
  cleanup_current
  stop_receiver

  if [[ -n $partial_file ]]; then
    rm -f "$partial_file" || true
    partial_file=
  fi

  for configmap_target in "${created_configmaps[@]}"; do
    IFS='|' read -r configmap_namespace configmap_name <<< "$configmap_target"
    kubectl -n "$configmap_namespace" delete "configmap/$configmap_name" --ignore-not-found --wait=true --timeout=2m >/dev/null 2>&1 || \
      printf 'Warning: could not remove temporary ConfigMap %s/%s\n' "$configmap_namespace" "$configmap_name" >&2
  done

  rm -f "$token_file" "$manifest_file" "$ready_file" "$certificate_file" "$private_key_file" 2>/dev/null || true
  exit "$exit_code"
}
trap cleanup_on_exit EXIT

python3 -c 'import secrets,sys; open(sys.argv[1],"w",encoding="ascii").write(secrets.token_hex(32))' "$token_file"
chmod 600 "$token_file"
for ((index = 0; index < pvc_count; index++)); do
  IFS='|' read -r namespace pvc_name pvc_size <<< "${pvc_targets[$index]}"
  printf '%s\t%s\n' "$namespace" "$pvc_name" >> "$manifest_file"
done
chmod 600 "$manifest_file"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -subj "/CN=homelab-local-backup" \
  -keyout "$private_key_file" -out "$certificate_file" >/dev/null 2>&1
certificate_fingerprint=$(python3 -c 'import hashlib,ssl,sys; pem=open(sys.argv[1],encoding="ascii").read(); print(hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem)).hexdigest())' "$certificate_file")

for namespace in "${namespaces[@]}"; do
  configmap_name="hb-sender-$run_id"
  kubectl -n "$namespace" create configmap "$configmap_name" \
    --from-file=sender.py="$script_dir/homelab-backup-sender.py" >/dev/null
  created_configmaps+=("$namespace|$configmap_name")
done

python3 "$script_dir/homelab-backup-receiver.py" \
  --bind "$receiver_host" \
  --port 0 \
  --root "$backup_dir" \
  --token-file "$token_file" \
  --manifest "$manifest_file" \
  --certificate "$certificate_file" \
  --private-key "$private_key_file" \
  --ready-file "$ready_file" > "$receiver_log" 2>&1 &
receiver_pid=$!

for ((attempt = 0; attempt < 100; attempt++)); do
  if [[ -s $ready_file ]]; then
    receiver_port=$(cat "$ready_file")
    break
  fi
  if ! kill -0 "$receiver_pid" 2>/dev/null; then
    cat "$receiver_log" >&2
    printf 'The local TLS receiver failed to start.\n' >&2
    exit 1
  fi
  sleep 0.1
done
if [[ -z $receiver_port ]]; then
  printf 'The local TLS receiver did not become ready.\n' >&2
  exit 1
fi

create_sender_pod() {
  local namespace=$1 pod_name=$2 configmap_name=$3 source_pvc=${4:-} ping_mode=${5:-false}
  local token_value
  token_value=$(cat "$token_file")
  if [[ $ping_mode == true ]]; then
    kubectl -n "$namespace" create -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod_name
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
  - name: sender
    image: $sender_image
    imagePullPolicy: IfNotPresent
    command:
    - python3
    - /backup-tools/sender.py
    - --ping
    env:
    - name: BACKUP_RECEIVER_HOST
      value: $receiver_host
    - name: BACKUP_RECEIVER_PORT
      value: "$receiver_port"
    - name: BACKUP_TOKEN
      value: $token_value
    - name: BACKUP_CERT_SHA256
      value: $certificate_fingerprint
    volumeMounts:
    - name: backup-tools
      mountPath: /backup-tools
      readOnly: true
  volumes:
  - name: backup-tools
    configMap:
      name: $configmap_name
EOF
  else
    local pvc_name=$source_pvc
    kubectl -n "$namespace" create -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod_name
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
  - name: sender
    image: $sender_image
    imagePullPolicy: IfNotPresent
    command:
    - python3
    - /backup-tools/sender.py
    env:
    - name: BACKUP_RECEIVER_HOST
      value: $receiver_host
    - name: BACKUP_RECEIVER_PORT
      value: "$receiver_port"
    - name: BACKUP_TOKEN
      value: $token_value
    - name: BACKUP_CERT_SHA256
      value: $certificate_fingerprint
    - name: BACKUP_NAMESPACE
      value: $namespace
    - name: BACKUP_PVC
      value: $pvc_name
    volumeMounts:
    - name: data
      mountPath: /export
      readOnly: true
    - name: backup-tools
      mountPath: /backup-tools
      readOnly: true
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: $active_clone_pvc
      readOnly: true
  - name: backup-tools
    configMap:
      name: $configmap_name
EOF
  fi
}

wait_for_pod_terminal() {
  local namespace=$1 pod_name=$2 timeout_seconds=$3
  local deadline=$((SECONDS + timeout_seconds))
  local phase
  while (( SECONDS < deadline )); do
    if phase=$(kubectl --request-timeout=15s -n "$namespace" get pod "$pod_name" -o jsonpath='{.status.phase}' 2>/dev/null); then
      case "$phase" in
        Succeeded)
          return 0
          ;;
        Failed)
          kubectl -n "$namespace" logs "$pod_name" >&2 || true
          return 1
          ;;
      esac
    fi
    sleep 5
  done
  printf 'Timed out waiting for pod %s/%s to finish.\n' "$namespace" "$pod_name" >&2
  kubectl -n "$namespace" logs "$pod_name" >&2 || true
  return 1
}

probe_pod="hb-probe-$run_id"
probe_configmap="hb-sender-$run_id"
create_sender_pod immich "$probe_pod" "$probe_configmap" "" true
probe_pod_created=true
wait_for_pod_terminal immich "$probe_pod" 300
probe_logs=$(kubectl -n immich logs "$probe_pod")
if ! printf '%s\n' "$probe_logs" | grep -Fq 'HOMELAB_RECEIVER_OK'; then
  printf 'The cluster cannot reach the temporary receiver at %s:%s. No PVC snapshots were started.\n' "$receiver_host" "$receiver_port" >&2
  exit 1
fi
kubectl -n immich delete "pod/$probe_pod" --ignore-not-found --wait=true --timeout=5m >/dev/null
probe_pod_created=false

for ((index = 0; index < pvc_count; index++)); do
  IFS='|' read -r active_namespace pvc_name pvc_size <<< "${pvc_targets[$index]}"
  pvc_index=$((index + 1))
  snapshot_name="hb-snap-$run_id-$pvc_index"
  clone_pvc="hb-clone-$run_id-$pvc_index"
  export_pod="hb-export-$run_id-$pvc_index"
  configmap_name="hb-sender-$run_id"
  namespace_dir="$backup_dir/$active_namespace"
  archive="$namespace_dir/$pvc_name.tar.zst"
  partial_file="$archive.partial"

  mkdir -p "$namespace_dir"
  printf '\n[%s/%s] Snapshotting %s (%s)...\n' "$pvc_index" "$pvc_count" "$active_namespace/$pvc_name" "$pvc_size"

  kubectl -n "$active_namespace" create -f - <<EOF
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: $snapshot_name
spec:
  volumeSnapshotClassName: $snapshot_class
  source:
    persistentVolumeClaimName: $pvc_name
EOF
  active_snapshot=$snapshot_name
  snapshot_created=true
  kubectl -n "$active_namespace" wait --for='jsonpath={.status.readyToUse}=true' --timeout=30m "volumesnapshot/$snapshot_name"

  kubectl -n "$active_namespace" create -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $clone_pvc
spec:
  accessModes:
  - ReadWriteOnce
  storageClassName: $snapshot_class
  resources:
    requests:
      storage: $pvc_size
  dataSource:
    name: $snapshot_name
    kind: VolumeSnapshot
    apiGroup: snapshot.storage.k8s.io
EOF
  active_clone_pvc=$clone_pvc
  clone_created=true

  create_sender_pod "$active_namespace" "$export_pod" "$configmap_name" "$pvc_name" false
  active_export_pod=$export_pod
  export_pod_created=true
  wait_for_pod_terminal "$active_namespace" "$export_pod" 86400

  sender_logs=$(kubectl -n "$active_namespace" logs "$export_pod")
  if ! printf '%s\n' "$sender_logs" | grep -Fq "HOMELAB_UPLOAD_OK $active_namespace/$pvc_name "; then
    printf 'The receiver did not confirm %s/%s.\n' "$active_namespace" "$pvc_name" >&2
    printf '%s\n' "$sender_logs" >&2
    exit 1
  fi
  if [[ ! -s $partial_file ]]; then
    printf 'Receiver did not create a non-empty archive for %s/%s.\n' "$active_namespace" "$pvc_name" >&2
    exit 1
  fi

  mv "$partial_file" "$archive"
  partial_file=
  printf '%s\t%s\t%s\t%s\n' "$active_namespace" "$pvc_name" "$pvc_size" "$archive" >> "$backup_dir/backup-info.txt"
  printf 'Saved %s\n' "$archive"

  cleanup_current
done

printf '\nBackup complete: %s\n' "$backup_dir"
