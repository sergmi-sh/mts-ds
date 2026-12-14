environment       = "prod"
kubeconfig        = "~/.kube/config"
contexts          = { eu = "cj-prod-eu", ap = "cj-prod-ap", us = "cj-prod-us" }
istio_replicas    = { istiod = 3, gateway = 93 }
monitoring_values = "monitoring-values-prod.yaml"
