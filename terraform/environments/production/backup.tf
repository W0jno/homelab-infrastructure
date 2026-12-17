# Weekly vzdump job (cluster-wide, so each node writes to its own `local`).
# Created by hand in the Proxmox UI and imported:
#   terraform import proxmox_backup_job.weekly backup-4c61c14c-49d0
# The guest list is built from the guests defined in this directory, so a new
# LXC/VM is backed up without editing the job. Values are copied, not resource
# references, so `destroy -target` of the k3s VMs does not destroy the job too.
locals {
  backup_vmids = sort([for id in concat(
    [proxmox_virtual_environment_vm.ubuntu_template.vm_id],
    [for node in var.k3s_nodes : node.vm_id],
    [for lxc in local.service_lxcs : lxc.vm_id],
    [local.homepage.vm_id, var.immich.vm_id],
  ) : tostring(id)])
}

resource "proxmox_backup_job" "weekly" {
  id             = "backup-4c61c14c-49d0"
  schedule       = "sun 01:00"
  storage        = "local"
  mode           = "snapshot"
  compress       = "zstd"
  enabled        = true
  notes_template = "{{guestname}}"
  vmid           = local.backup_vmids
  prune_backups = {
    keep-last = "1"
  }
  fleecing = {
    enabled = false
  }
}
