terraform {
  required_providers {
    helm = { source = "hashicorp/helm" }
  }
}

variable "cluster" { type = string }
variable "environment" { type = string }
variable "monitoring_values" { type = string }
variable "istio_replicas" {
  type = object({ istiod = number, gateway = number })
  validation {
    condition     = alltrue([for n in var.istio_replicas : n >= 1 && n == floor(n)])
    error_message = "Istio replica counts must be positive integers."
  }
}

locals {
  istio_repo    = "https://istio-release.storage.googleapis.com/charts"
  istio_version = "1.29.2"

  # В prod распределяем реплики обоих компонентов по зонам.
  spread = {
    maxSkew           = 1
    topologyKey       = "topology.kubernetes.io/zone"
    whenUnsatisfiable = "DoNotSchedule"
  }

  profiles = {
    dev = {
      istiod = {
        resources = { requests = { cpu = "250m", memory = "256Mi" } }
      }
      gateway = {
        resources = {
          requests = { cpu = "250m", memory = "256Mi" }
          limits   = { cpu = "1", memory = "512Mi" }
        }
      }
    }
    prod = {
      istiod = {
        resources = { requests = { cpu = "1000m", memory = "2048Mi" } }
        topologySpreadConstraints = [merge(local.spread, {
          labelSelector = { matchLabels = { app = "istiod" } }
        })]
      }
      gateway = {
        resources = {
          requests = { cpu = "2000m", memory = "2048Mi" }
          limits   = { cpu = "4", memory = "4096Mi" }
        }
        podDisruptionBudget = { maxUnavailable = 1 }
        topologySpreadConstraints = [merge(local.spread, {
          labelSelector = { matchLabels = { istio = "ingress" } }
        })]
      }
    }
  }

  istiod = merge(local.profiles[var.environment].istiod, {
    replicaCount     = var.istio_replicas.istiod
    autoscaleEnabled = false
    nodeSelector     = { pool = "control" }
    meshConfig = {
      enablePrometheusMerge = false
      defaultConfig         = { holdApplicationUntilProxyStarts = true }
      discoverySelectors = [{
        matchExpressions = [{
          key      = "kubernetes.io/metadata.name"
          operator = "In"
          values   = ["istio-system", "istio-ingress", "cj"]
        }]
      }]
    }
    global = { proxy = { startupProbe = { enabled = true, failureThreshold = 120 } } }
  })

  gateway = merge(local.profiles[var.environment].gateway, {
    replicaCount = var.istio_replicas.gateway
    autoscaling  = { enabled = false }
    nodeSelector = { pool = "control" }
    labels       = { istio = "ingress" }
    service = {
      type = "NodePort"
      ports = [
        { name = "https", protocol = "TCP", port = 443, targetPort = 8443, nodePort = 30443 },
        { name = "tcp-ssh", protocol = "TCP", port = 22, targetPort = 2222, nodePort = 30022 },
      ]
    }
  })
}

resource "helm_release" "base" {
  name             = "istio-base"
  repository       = local.istio_repo
  chart            = "base"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
}

resource "helm_release" "istiod" {
  name             = "istiod"
  repository       = local.istio_repo
  chart            = "istiod"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  values           = [yamlencode(local.istiod)]
  depends_on       = [helm_release.base]
}

resource "helm_release" "gateway" {
  name             = "istio-ingress"
  repository       = local.istio_repo
  chart            = "gateway"
  version          = local.istio_version
  namespace        = "istio-ingress"
  create_namespace = true
  values           = [yamlencode(local.gateway)]
  depends_on       = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "82.4.0"
  namespace        = "monitoring"
  create_namespace = true
  values           = [var.monitoring_values]
  set = [{
    name  = "prometheus.prometheusSpec.externalLabels.cluster"
    value = var.cluster
  }]
}
