

resource "azurerm_resource_group" "homelabrg" {
  name     = "homelabrg-resource-group"
  location = var.region
}

# Create the VNET
resource "azurerm_virtual_network" "homelabrg-vnet" {
  name                = "${var.region}-${var.environment}-${var.app_name}-vnet"
  address_space       = ["10.10.0.0/16"]
  location            = azurerm_resource_group.homelabrg.location
  resource_group_name = azurerm_resource_group.homelabrg.name
  tags = {
    environment = var.environment
  }
}

locals {
  aci_subnet_cidr        = "10.10.2.0/29"
  aci_usable_backend_ips = [for offset in [4, 5, 6] : cidrhost(local.aci_subnet_cidr, offset)]
}

resource "azurerm_subnet" "homelabrg-subnet" {
  name                 = "homelabrgSubnet" # do not rename
  resource_group_name  = azurerm_resource_group.homelabrg.name
  virtual_network_name = azurerm_virtual_network.homelabrg-vnet.name
  address_prefixes     = ["10.10.0.0/24"]

  delegation {
    name = "aci-delegation"
    service_delegation {
      name    = "Microsoft.ContainerInstance/containerGroups"
      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }

}

resource "azurerm_subnet" "homelabrg-subnet-aci" {
  name                 = "homelabrgSubnetAci"
  resource_group_name  = azurerm_resource_group.homelabrg.name
  virtual_network_name = azurerm_virtual_network.homelabrg-vnet.name
  address_prefixes     = [local.aci_subnet_cidr]

  delegation {
    name = "aci-delegation"
    service_delegation {
      name    = "Microsoft.ContainerInstance/containerGroups"
      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }
}


resource "azurerm_public_ip" "homelabrg" {
  name                = "${var.app_name}-PublicIP"
  location            = azurerm_resource_group.homelabrg.location
  resource_group_name = azurerm_resource_group.homelabrg.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_public_ip" "homelabrg_egress" {
  name                = "${var.app_name}-EgressPublicIP"
  location            = azurerm_resource_group.homelabrg.location
  resource_group_name = azurerm_resource_group.homelabrg.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_nat_gateway" "homelabrg" {
  name                = "${var.app_name}-NatGateway"
  location            = azurerm_resource_group.homelabrg.location
  resource_group_name = azurerm_resource_group.homelabrg.name
  sku_name            = "Standard"
}

resource "azurerm_nat_gateway_public_ip_association" "homelabrg" {
  nat_gateway_id       = azurerm_nat_gateway.homelabrg.id
  public_ip_address_id = azurerm_public_ip.homelabrg_egress.id
}

resource "azurerm_subnet_nat_gateway_association" "homelabrg_delegated" {
  subnet_id      = azurerm_subnet.homelabrg-subnet.id
  nat_gateway_id = azurerm_nat_gateway.homelabrg.id
}

resource "azurerm_subnet_nat_gateway_association" "homelabrg_aci" {
  subnet_id      = azurerm_subnet.homelabrg-subnet-aci.id
  nat_gateway_id = azurerm_nat_gateway.homelabrg.id
}

resource "azurerm_lb" "homelabrg" {
  name                = "${var.app_name}-LoadBalancer"
  location            = azurerm_resource_group.homelabrg.location
  resource_group_name = azurerm_resource_group.homelabrg.name
  sku                 = "Standard"

  frontend_ip_configuration {
    name                 = "${var.app_name}-FrontendIpConfig"
    public_ip_address_id = azurerm_public_ip.homelabrg.id
  }
}


resource "azurerm_lb_probe" "http_probe" {
  name                = "${var.app_name}-HttpProbe"
  loadbalancer_id     = azurerm_lb.homelabrg.id
  protocol            = "Http"
  port                = 80
  request_path        = "/healthz"
  interval_in_seconds = 5
  number_of_probes    = 2
}

resource "azurerm_lb_probe" "https_probe" {
  name                = "${var.app_name}-HttpsProbe"
  loadbalancer_id     = azurerm_lb.homelabrg.id
  protocol            = "Tcp"
  port                = 443
  interval_in_seconds = 5
  number_of_probes    = 2
}


resource "azurerm_lb_rule" "homelabrg-http" {
  name                           = "HTTPRule"
  loadbalancer_id                = azurerm_lb.homelabrg.id
  frontend_ip_configuration_name = azurerm_lb.homelabrg.frontend_ip_configuration[0].name
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.homelabrg.id]
  probe_id                       = azurerm_lb_probe.http_probe.id
  protocol                       = "Tcp"
  frontend_port                  = 80
  backend_port                   = 80
  idle_timeout_in_minutes        = 15
  disable_outbound_snat          = true
}

resource "azurerm_lb_rule" "homelabrg-https" {
  name                           = "HTTPSRule"
  loadbalancer_id                = azurerm_lb.homelabrg.id
  frontend_ip_configuration_name = azurerm_lb.homelabrg.frontend_ip_configuration[0].name
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.homelabrg.id]
  probe_id                       = azurerm_lb_probe.https_probe.id
  protocol                       = "Tcp"
  frontend_port                  = 443
  backend_port                   = 443
  idle_timeout_in_minutes        = 15
  disable_outbound_snat          = true
}

resource "azurerm_subnet" "homelabrg-subnet-non-delegated" {
  name                 = "homelabrgSubnetNonDelegated"
  resource_group_name  = azurerm_resource_group.homelabrg.name
  virtual_network_name = azurerm_virtual_network.homelabrg-vnet.name
  address_prefixes     = ["10.10.1.0/24"] // Ensure this doesn't overlap
}

resource "azurerm_network_interface" "homelabrg_non_delegated" {
  name                = "${var.app_name}-nic"
  location            = azurerm_resource_group.homelabrg.location
  resource_group_name = azurerm_resource_group.homelabrg.name

  ip_configuration {
    name                          = "${var.app_name}-internal"
    subnet_id                     = azurerm_subnet.homelabrg-subnet-non-delegated.id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_lb_backend_address_pool" "homelabrg" {
  name            = "homelabrg-backend-pool"
  loadbalancer_id = azurerm_lb.homelabrg.id

}

resource "azurerm_lb_backend_address_pool_address" "homelabrg_aci_pool" {
  for_each                = toset(local.aci_usable_backend_ips)
  name                    = "homelabrg-aci-${replace(each.value, ".", "-")}"
  backend_address_pool_id = azurerm_lb_backend_address_pool.homelabrg.id
  virtual_network_id      = azurerm_virtual_network.homelabrg-vnet.id
  ip_address              = each.value
}


resource "azurerm_network_security_group" "homelab_nsg" {
  name                = "${var.app_name}-NSG"
  location            = azurerm_resource_group.homelabrg.location
  resource_group_name = azurerm_resource_group.homelabrg.name

  security_rule {
    name                       = "Allow-HTTP"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefixes    = var.allowed_http_cidrs
    destination_address_prefix = local.aci_subnet_cidr
  }

  security_rule {
    name                       = "Allow-HTTPS"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefixes    = var.allowed_http_cidrs
    destination_address_prefix = local.aci_subnet_cidr
  }

  security_rule {
    name                       = "Allow-AzureLoadBalancer-Inbound"
    priority                   = 120
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["80", "443"]
    source_address_prefix      = "AzureLoadBalancer"
    destination_address_prefix = local.aci_subnet_cidr
  }

  security_rule {
    name                       = "Deny-All-Inbound"
    priority                   = 4096
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                         = "Allow-HTTPS-Egress"
    priority                     = 100
    direction                    = "Outbound"
    access                       = "Allow"
    protocol                     = "Tcp"
    source_port_range            = "*"
    destination_port_range       = tostring(var.origin_port)
    source_address_prefix        = local.aci_subnet_cidr
    destination_address_prefixes = var.allowed_egress_cidrs
  }

  security_rule {
    name                       = "Allow-DNS-UDP-Egress"
    priority                   = 110
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Udp"
    source_port_range          = "*"
    destination_port_range     = "53"
    source_address_prefix      = local.aci_subnet_cidr
    destination_address_prefix = "[REDACTED-public_ip]"
  }

  security_rule {
    name                       = "Allow-DNS-TCP-Egress"
    priority                   = 111
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "53"
    source_address_prefix      = local.aci_subnet_cidr
    destination_address_prefix = "[REDACTED-public_ip]"
  }

  security_rule {
    name                       = "Deny-All-Outbound"
    priority                   = 4096
    direction                  = "Outbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "homelabrg_delegated" {
  subnet_id                 = azurerm_subnet.homelabrg-subnet.id
  network_security_group_id = azurerm_network_security_group.homelab_nsg.id
}

resource "azurerm_subnet_network_security_group_association" "homelabrg_aci" {
  subnet_id                 = azurerm_subnet.homelabrg-subnet-aci.id
  network_security_group_id = azurerm_network_security_group.homelab_nsg.id
}

resource "azurerm_subnet_network_security_group_association" "homelabrg_non_delegated" {
  subnet_id                 = azurerm_subnet.homelabrg-subnet-non-delegated.id
  network_security_group_id = azurerm_network_security_group.homelab_nsg.id
}


locals {
  container_config = {
    name   = "${var.app_name}-containergroup"
    image  = var.nginx_image
    cpu    = "0.5"
    memory = "1.5"
    ports  = [80, 443]
  }
}

resource "azurerm_container_group" "homelab_container_group" {
  name                = local.container_config.name
  location            = azurerm_resource_group.homelabrg.location
  resource_group_name = azurerm_resource_group.homelabrg.name
  os_type             = "Linux"
  restart_policy      = "Always"

  depends_on = [
    azurerm_subnet_network_security_group_association.homelabrg_aci,
    azurerm_subnet_nat_gateway_association.homelabrg_aci,
  ]

  container {
    name   = local.container_config.name
    image  = local.container_config.image
    cpu    = local.container_config.cpu
    memory = local.container_config.memory

    dynamic "ports" {
      for_each = local.container_config.ports

      content {
        port     = ports.value
        protocol = "TCP"
      }
    }

    # Generate hardened NGINX redirect/health configuration on startup
    # without embedding any home-server hostname, IP, or port.
    commands = [
      "/bin/sh",
      "-c",
      <<-EOT
      cat <<'EOF' > /etc/nginx/nginx.conf
      worker_processes auto;
      error_log /dev/stderr crit;

      events {
          worker_connections 1024;
      }

      http {
          server_tokens off;
          access_log off;
          include /etc/nginx/mime.types;
          default_type application/octet-stream;

          server {
              listen 80;
              location = /healthz {
                  access_log off;
                  return 200 "ok\n";
              }
              location / {
                  return 301 https://$host$request_uri;
              }
          }
      }
      EOF
      ${var.origin_host != "" ? <<-STREAM_CONF
      cat <<'EOF' >> /etc/nginx/nginx.conf

      stream {
          resolver [REDACTED-public_ip] valid=30s ipv6=off;
          resolver_timeout 5s;
          map "" $origin_upstream {
              default "${var.origin_host}:${var.origin_port}";
          }
          server {
              listen 443;
              proxy_pass $origin_upstream;
              proxy_connect_timeout 5s;
              proxy_timeout 300s;
          }
      }
      EOF
      STREAM_CONF
    : ""}

      exec nginx -g 'daemon off;'
      EOT
  ]
}

subnet_ids      = [azurerm_subnet.homelabrg-subnet-aci.id]
ip_address_type = "Private"

}

