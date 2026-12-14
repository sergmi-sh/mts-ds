environment       = "dev"
kubeconfig        = "~/.kube/config"
contexts          = { eu = "cj-dev-eu" }
istio_replicas    = { istiod = 1, gateway = 1 }
monitoring_values = "monitoring-values-dev.yaml"
