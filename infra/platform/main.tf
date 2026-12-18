terraform {
  required_version = ">= 1.11, < 2"
  backend "s3" {}
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "3.1.1"
    }
  }
}

variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Choose dev or prod."
  }
}
variable "contexts" { type = map(string) }
variable "kubeconfig" { type = string }
variable "monitoring_values" { type = string }
variable "istio_replicas" { type = object({ istiod = number, gateway = number }) }

locals {
  monitoring_values = file("${path.root}/${var.monitoring_values}")
}

provider "helm" {
  kubernetes = { config_path = pathexpand(var.kubeconfig), config_context = var.contexts["eu"] }
}

provider "helm" {
  alias      = "asia"
  kubernetes = { config_path = pathexpand(var.kubeconfig), config_context = lookup(var.contexts, "ap", var.contexts["eu"]) }
}

provider "helm" {
  alias      = "america"
  kubernetes = { config_path = pathexpand(var.kubeconfig), config_context = lookup(var.contexts, "us", var.contexts["eu"]) }
}

module "europe" {
  source            = "./region"
  cluster           = var.contexts["eu"]
  environment       = var.environment
  istio_replicas    = var.istio_replicas
  monitoring_values = local.monitoring_values
}

module "asia" {
  source            = "./region"
  count             = var.environment == "prod" ? 1 : 0
  providers         = { helm = helm.asia }
  cluster           = var.contexts["ap"]
  environment       = var.environment
  istio_replicas    = var.istio_replicas
  monitoring_values = local.monitoring_values
}

module "america" {
  source            = "./region"
  count             = var.environment == "prod" ? 1 : 0
  providers         = { helm = helm.america }
  cluster           = var.contexts["us"]
  environment       = var.environment
  istio_replicas    = var.istio_replicas
  monitoring_values = local.monitoring_values
}
