#!/bin/bash

PATH=$PATH:$(pwd)

source hostlist.sh

CURRENT_DIR=$(pwd)

GENERATED_CONFIG_DIR=$CURRENT_DIR/generated-config

### Define the first controlplane IP to init the talos kubernetes cluster
IP_RANGE_CONTROLPLANE1="$(echo $IP_SUBNET | cut -d. -f1-3).101"

### Setup talosconfig access
export TALOSCONFIG=$(realpath ${GENERATED_CONFIG_DIR}/talosconfig)
talosctl config endpoint $IP_RANGE_CONTROLPLANE1
talosctl config node $IP_RANGE_CONTROLPLANE1

# Define the VM names array
vms=($(echo "$hostlist" | awk '{print $2}'))

gateway_api_install() {
  kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
}

local_path_provisioner_install() {
  curl -s https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.38/deploy/local-path-storage.yaml \
    | sed -e 's+/opt/local-path-provisioner+/var/lib/local-path-provisioner+g' \
    | sed -z 's+kind: Namespace\nmetadata:+kind: Namespace\nmetadata:\n  labels:\n    pod-security.kubernetes.io/enforce: privileged+g' \
    | kubectl apply -f -
}

istio_ambient_install() {
helm repo add istio https://blob.istio.io/istio-release/charts --force-update
helm repo update istio

helm install istio-base istio/base -n istio-system --create-namespace

kubectl label namespace istio-system \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged

helm install istiod istio/istiod --namespace istio-system --set profile=ambient
helm install istio-cni istio/cni -n istio-system --set profile=ambient
helm install ztunnel istio/ztunnel -n istio-system
}

metrics_server_install() {
  kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
  kubectl patch deployment metrics-server -n kube-system --type='json' \
  -p='[{"op": "add", "path": "/spec/template/spec/containers/0/args/-", "value": "--kubelet-insecure-tls"}]'
}

cilium_install() {
helm repo add cilium https://helm.cilium.io/ --force-update
helm repo update istio

helm install \
    cilium \
    cilium/cilium \
    --version 1.20.5 \
    --namespace kube-system \
    --set ipam.mode=kubernetes \
    --set kubeProxyReplacement=true \
    --set securityContext.capabilities.ciliumAgent="{CHOWN,KILL,NET_ADMIN,NET_RAW,IPC_LOCK,SYS_ADMIN,SYS_RESOURCE,DAC_OVERRIDE,FOWNER,SETGID,SETUID}" \
    --set securityContext.capabilities.cleanCiliumState="{NET_ADMIN,SYS_ADMIN,SYS_RESOURCE}" \
    --set cgroup.autoMount.enabled=false \
    --set cgroup.hostRoot=/sys/fs/cgroup \
    --set k8sServiceHost=localhost \
    --set k8sServicePort=7445 \
    --set nodePort.enabled=true \
    --set nodePort.addresses="${IP_SUBNET}" \
    --set cni.exclusive=false \
    --set socketLB.hostNamespaceOnly=true \
    --set l2announcements.enabled=true \
    --set operator.replicas=1 \
    --set envoy.enabled=false \
    --set gatewayAPI.enabled=true \
    --set gatewayAPI.enableAlpn=true \
    --set gatewayAPI.enableAppProtocol=true
}

### It is assumed that all VMs are booted with Dynamic IPs.
### Then we will get the current Dynamic IPs to reconfig the IP and provision the cluster.
for vm in ${vms[*]}; do
  APPLIED_IP_ADDR="$(echo "$hostlist" | grep $vm | awk '{print $1}')"
  export NODE_IP=$(virsh domifaddr --source arp $vm | egrep '/' | awk '{print $4}' | cut -d/ -f1)
  echo "Found current IP Address of $vm: $NODE_IP"
  talosctl get address --nodes $NODE_IP --insecure

  # Set node role to controlplane/worker
  K8S_SERVER_STRING="controlplane"
  K8S_MODE="controlplane"

  if [[ "$vm" == *"$K8S_SERVER_STRING"*  ]]; then
  echo "Applying Talos Config for $vm as kubernetes $K8S_MODE node"
  else
  K8S_MODE="worker"
  echo "Applying Talos Config for $vm as kubernetes $K8S_MODE node"
  fi

  if [[ "$K8S_MODE" == "controlplane"  ]]; then
    talosctl apply-config --insecure --nodes $NODE_IP \
      --file $GENERATED_CONFIG_DIR/controlplane.yaml \
      --config-patch @${GENERATED_CONFIG_DIR}/machineconfig-$vm.yaml

    ### Add delay 30s for applying current talos config
    echo "Wait until address applied (30s)..."
    sleep 30s
    if [[ "$APPLIED_IP_ADDR" == "$IP_RANGE_CONTROLPLANE1" ]]; then 
      echo "Bootstrapping the first controlplane node..."
      talosctl bootstrap -n $APPLIED_IP_ADDR -e $APPLIED_IP_ADDR --talosconfig="${GENERATED_CONFIG_DIR}/talosconfig"
      
      ### Setup and kubeconfig
      talosctl -n $APPLIED_IP_ADDR -e $APPLIED_IP_ADDR kubeconfig ${GENERATED_CONFIG_DIR}/kubeconfig
      export KUBECONFIG=${GENERATED_CONFIG_DIR}/kubeconfig

      echo "Waiting for complete bootstrapping..."
      while true; do
        if curl -k -s "https://$APPLIED_IP_ADDR:6443/healthz" > /dev/null; then
            echo "Exiting loop: Kubernetes API Server is reachable."; sleep 10s; break;
        else
            echo "Retrying to reach Kubernetes API Server..."; sleep 5;
        fi
      done

      kubectl get node

      echo "Installing Gateway API CRDs..."
      gateway_api_install

      echo "Installing Cilium CNI..."
      cilium_install

      # echo "Installing Local Path Provisioner..."
      # local_path_provisioner_install

      echo "Installing Istio Ambient Mode..."
      istio_ambient_install

      echo "Installing Metrics Server..."
      metrics_server_install
    fi
  else
    talosctl apply-config --insecure --nodes $NODE_IP \
      --file $GENERATED_CONFIG_DIR/worker.yaml \
      --config-patch @${GENERATED_CONFIG_DIR}/machineconfig-$vm.yaml
    echo "Wait until address applied (30s)..."
    sleep 30s
  fi
done
