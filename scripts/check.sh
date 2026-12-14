#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

terraform fmt -check -recursive infra
for root in terraform platform; do
  export TF_DATA_DIR="$work/$root"
  terraform -chdir="infra/$root" init -backend=false -input=false -lockfile=readonly
  terraform -chdir="infra/$root" validate
done

k8s=1.35.0
schemas='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
for env in dev prod; do
  for app in control-api ssh-gateway worker-agent; do
    chart="deploy/$app"
    values="$chart/values-$env.yaml"
    ns=cj
    if [[ $app == worker-agent ]]; then ns=execution; fi
    helm lint "$chart" -f "$values" --kube-version "$k8s"
    helm template "$app" "$chart" -n "$ns" -f "$values" --kube-version "$k8s" |
      kubeconform -strict -summary -kubernetes-version "$k8s" \
        -schema-location default -schema-location "$schemas"
  done
done

# Релизы из infra/platform/region/main.tf. Скачиваем один раз для обоих окружений.
istio=1.29.2
repo=https://istio-release.storage.googleapis.com/charts
charts=$work
istiod=istiod
for chart in base istiod gateway; do
  if ! helm pull "$chart" --repo "$repo" --version "$istio" --untar --untardir "$work"; then
    echo "Берём чарты из официального архива Istio $istio"
    curl -fsSL "https://github.com/istio/istio/releases/download/$istio/istio-$istio-linux-amd64.tar.gz" -o "$work/istio.tgz"
    echo "904bbf1b917dd0135aa55b99cbfa34edd0a188fdeeeef09bb995d8e8e3165112  $work/istio.tgz" | sha256sum -c -
    tar -xzf "$work/istio.tgz" -C "$work" "istio-$istio/manifests/charts"
    charts="$work/istio-$istio/manifests/charts"
    istiod="istio-control/istio-discovery"
    break
  fi
done
helm pull kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
  --version 82.4.0 --untar --untardir "$work"

# Получаем значения Istio из регионального модуля без подключения к S3.
mkdir "$work/region"
cp infra/platform/{region/main.tf,.terraform.lock.hcl} "$work/region/"
# В .tfvars есть ещё параметры подключения из корневого модуля.
printf '%s\n' 'variable "kubeconfig" {}' 'variable "contexts" {}' > "$work/region/connection.tf"
export TF_DATA_DIR="$work/platform"

# У base нет настроек окружения.
helm template istio-base "$charts/base" -n istio-system --kube-version "$k8s" >/dev/null
for env in dev prod; do
  echo "Istio и Prometheus ($env)"
  for chart in istiod gateway; do
    terraform -chdir="$work/region" console -var-file="$PWD/infra/platform/envs/$env.tfvars" \
      <<< "base64encode(yamlencode(local.$chart))" | tr -d '"' | base64 -d > "$work/$chart.yaml"
  done
  helm template istiod "$charts/$istiod" -n istio-system --kube-version "$k8s" \
    -f "$work/istiod.yaml" >/dev/null
  helm template istio-ingress "$charts/gateway" -n istio-ingress --kube-version "$k8s" \
    -f "$work/gateway.yaml" >/dev/null
  helm template monitoring "$work/kube-prometheus-stack" -n monitoring --kube-version "$k8s" \
    -f "infra/platform/monitoring-values-$env.yaml" --include-crds > "$work/monitoring.yaml"

  for crd in prometheuses servicemonitors podmonitors prometheusrules; do
    grep -Fx "  name: $crd.monitoring.coreos.com" "$work/monitoring.yaml"
  done
  grep -Fx -A2 "kind: Deployment" "$work/monitoring.yaml" | grep -Fx "  name: monitoring-kube-prometheus-operator"
  grep -Fx "kind: Prometheus" "$work/monitoring.yaml"
done
