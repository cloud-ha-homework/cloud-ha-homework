terraform {
  required_version = ">= 1.5.0"

  required_providers {
    yandex = {
      source = "yandex-cloud/yandex"
    }
  }
}

provider "yandex" {
  zone = "ru-central1-a"
}

variable "ssh_public_key" {
  description = "Public SSH key for the battle user (not the private key)"
  type        = string
}

locals {
  zones = ["ru-central1-a", "ru-central1-e"]
  cidrs = ["10.240.10.0/24", "10.240.20.0/24"]
}

data "yandex_compute_image" "ubuntu" {
  family    = "ubuntu-2404-lts"
  folder_id = "standard-images"
}

# Separate network: no existing monitoring resources are managed here.
resource "yandex_vpc_network" "web" {
  name = "kopnin-ha-network"
}

# Internet access for package installation without exposing backend VM addresses.
resource "yandex_vpc_gateway" "nat" {
  name = "kopnin-ha-nat"
  shared_egress_gateway {}
}

resource "yandex_vpc_route_table" "web" {
  name       = "kopnin-ha-routes"
  network_id = yandex_vpc_network.web.id

  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.nat.id
  }
}

resource "yandex_vpc_subnet" "web" {
  count          = 2
  name           = "kopnin-ha-subnet-${count.index + 1}"
  zone           = local.zones[count.index]
  network_id     = yandex_vpc_network.web.id
  v4_cidr_blocks = [local.cidrs[count.index]]
  route_table_id = yandex_vpc_route_table.web.id
}

resource "yandex_vpc_security_group" "web" {
  name       = "kopnin-ha-web-sg"
  network_id = yandex_vpc_network.web.id

  ingress {
    description    = "HTTP traffic from clients and load balancer health checks"
    protocol       = "TCP"
    port           = 80
    v4_cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description    = "Outbound access for packages and DNS"
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

# Two identical VM configurations, spread across different availability zones.
resource "yandex_compute_instance" "web" {
  count       = 2
  name        = "kopnin-ha-web-${count.index + 1}"
  hostname    = "kopnin-ha-web-${count.index + 1}"
  zone        = local.zones[count.index]
  platform_id = "standard-v3"

  resources {
    cores         = 2
    memory        = 2
    core_fraction = 100
  }

  scheduling_policy {
    preemptible = false
  }

  boot_disk {
    initialize_params {
      image_id = data.yandex_compute_image.ubuntu.id
      type     = "network-hdd"
      size     = 15
    }
  }

  network_interface {
    subnet_id          = yandex_vpc_subnet.web[count.index].id
    nat                = false
    security_group_ids = [yandex_vpc_security_group.web.id]
  }

  metadata = {
    user-data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
      ssh_public_key = trimspace(var.ssh_public_key)
    })
  }
}

# Automatically add both private VM addresses to the target group.
resource "yandex_lb_target_group" "web" {
  name = "kopnin-ha-targets"

  dynamic "target" {
    for_each = yandex_compute_instance.web

    content {
      subnet_id = target.value.network_interface[0].subnet_id
      address   = target.value.network_interface[0].ip_address
    }
  }
}

resource "yandex_lb_network_load_balancer" "web" {
  name = "kopnin-ha-nlb"
  type = "external"

  listener {
    name        = "http"
    port        = 80
    target_port = 80
    protocol    = "tcp"

    external_address_spec {
      ip_version = "ipv4"
    }
  }

  attached_target_group {
    target_group_id = yandex_lb_target_group.web.id

    healthcheck {
      name                = "http-healthcheck"
      interval            = 5
      timeout             = 2
      healthy_threshold   = 2
      unhealthy_threshold = 2

      http_options {
        port = 80
        path = "/"
      }
    }
  }
}

output "load_balancer_ip" {
  description = "Public IPv4 address of the network load balancer"
  value       = one(one(yandex_lb_network_load_balancer.web.listener).external_address_spec).address
}

output "web_instances" {
  description = "Backend VM names, zones and private addresses"
  value = [
    for vm in yandex_compute_instance.web : {
      name = vm.name
      zone = vm.zone
      ip   = vm.network_interface[0].ip_address
    }
  ]
}

