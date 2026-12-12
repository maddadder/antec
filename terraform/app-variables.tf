#############################
## Application - Variables ##
#############################

variable "app_name" {
  type        = string
  description = "This variable defines the application name used to build resources"
  default     = "homelab"
}

variable "region" {
  type        = string
  description = "Azure region code where the resource group will be created"
  default     = "westus2"
}

variable "environment" {
  type        = string
  description = "This variable defines the environment to be built"
  default     = "prod"
}

variable "nginx_image" {
  type        = string
  description = "Pinned container image for the edge Nginx reverse proxy"
  default     = "mcr.microsoft.com/mirror/docker/library/nginx:1.25"
}

variable "allowed_http_cidrs" {
  type        = list(string)
  description = "Source CIDRs permitted to reach public HTTP/HTTPS ingress ports"
  default     = ["0.0.0.0/0"]
}

variable "allowed_egress_cidrs" {
  type        = list(string)
  description = "Destination CIDRs permitted for HTTPS egress from the proxy subnet"
  default     = ["0.0.0.0/0"]
}

variable "origin_host" {
  type        = string
  description = "DDNS hostname of the TLS-terminating origin cluster (provided at apply time via TF_VAR_origin_host; never committed)"
  default     = ""
}

variable "origin_port" {
  type        = number
  description = "Port on the origin cluster for TLS passthrough"
  default     = 443
}
