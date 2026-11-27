#!/bin/bash

PATH=$PATH:$(pwd)

source hostlist.sh

# Define the VM names array
vms=($(echo "$hostlist" | awk '{print $2}'))

### Define the default directory gen
CURRENT_DIR=$(pwd)
GENERATED_CONFIG_DIR=$CURRENT_DIR/generated-config

IMAGE_DIR=$CURRENT_DIR/images
TEMPLATE_DISK_FILE="$IMAGE_DIR/metal-amd64.qcow2"

### VM Specs
VCPU=2
MEMORY_MB=4096
NETWORK_IFACE=virbr4

for vm in ${vms[*]}; do 
    IP_ADDR="$(echo "$hostlist" | grep $vm | awk '{print $1}')"
    CIDR="$(echo $IP_SUBNET | cut -d'/' -f2)"

    echo "Starting VM $vm with IP Address $IP_ADDR/$CIDR gateway $IP_GATEWAY"

if [[ $1 == "--provision" ]];
then
    cp -f $TEMPLATE_DISK_FILE $IMAGE_DIR/$vm.qcow2
    qemu-img resize $IMAGE_DIR/$vm.qcow2 +20G
    # qemu-img create -f qcow2 -F qcow2 -b $TEMPLATE_DISK_FILE $IMAGE_DIR/$vm.qcow2 20G

    virt-install \
    --name=$vm \
    --ram=$MEMORY_MB \
    --vcpus=$VCPU \
    --import \
    --disk path=$IMAGE_DIR/$vm.qcow2,device=disk,bus=virtio \
    --os-variant opensuse-unknown \
    --network bridge=$NETWORK_IFACE,model=virtio \
    --graphics vnc,listen=0.0.0.0 --noautoconsole \

    # give delay so that the first controlplane always boot first
    echo "Sleeping for 30s"
    sleep 30s
else
    virsh start $vm
fi

done

### Export kubeconfig and talosconfig
export TALOSCONFIG="${GENERATED_CONFIG_DIR}/talosconfig"
export KUBECONFIG="${GENERATED_CONFIG_DIR}/kubeconfig"

> $HOME/.ssh/known_hosts
