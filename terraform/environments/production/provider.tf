terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.78"
    }
  }
}

provider "proxmox" {
  endpoint  = var.proxmox_endpoint
  api_token = var.proxmox_api_token
  # The API serves the self-signed PVE cluster CA certificate and the provider has no
  # option to trust a custom CA. The API is reachable only from the LAN (no port forward).
  insecure = true
}