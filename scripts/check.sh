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
# В стандартном каталоге kubeconform нет схемы самого CustomResourceDefinition.
curl -fsSL "https://raw.githubusercontent.com/kubernetes/kubernetes/v$k8s/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json" -o "$work/api.json"
python3 - "$work/api.json" > "$work/customresourcedefinition_v1.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    schemas = json.load(source)["components"]["schemas"]
for schema in schemas.values():
    if "properties" in schema:
        schema.setdefault("additionalProperties", False)
root = next(key for key in schemas if key.endswith(".CustomResourceDefinition"))
json.dump({"$ref": "#/components/schemas/" + root, "components": {"schemas": schemas}}, sys.stdout)
PY

validate_manifests() {
  kubeconform -strict -summary -kubernetes-version "$k8s" -cache "$work/cache" \
    -schema-location default \
    -schema-location "$work/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' "$@"
}

check_release() {
  local name=$1 chart=$2 namespace=$3
  shift 3
  helm lint "$chart" --kube-version "$k8s" "$@"
  helm template "$name" "$chart" -n "$namespace" --kube-version "$k8s" --include-crds "$@" > "$work/$name.yaml"
  validate_manifests "$work/$name.yaml"
}

mkdir "$work/cache"
validate_manifests deploy/argocd monitoring
python3 -c 'import sys, yaml; yaml.safe_dump(yaml.safe_load(sys.stdin)["spec"], sys.stdout)' \
  < monitoring/rules/slo.yaml > "$work/slo.yaml"
promtool check rules "$work/slo.yaml"
cp scripts/slo.test.yaml "$work/"
promtool test rules "$work/slo.test.yaml"

# В архиве релиза Istio есть сразу все три чарта.
istio=1.29.2
curl -fsSL "https://github.com/istio/istio/releases/download/$istio/istio-$istio-linux-amd64.tar.gz" -o "$work/istio.tgz"
echo "904bbf1b917dd0135aa55b99cbfa34edd0a188fdeeeef09bb995d8e8e3165112  $work/istio.tgz" | sha256sum -c -
tar -xzf "$work/istio.tgz" -C "$work" "istio-$istio/manifests/charts"
charts="$work/istio-$istio/manifests/charts"
helm pull kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
  --version 82.4.0 --untar --untardir "$work"

# Получаем значения Istio из регионального модуля без подключения к S3.
mkdir "$work/region"
cp infra/platform/{region/main.tf,.terraform.lock.hcl} "$work/region/"
printf '%s\n' 'variable "kubeconfig" {}' 'variable "contexts" {}' > "$work/region/connection.tf"

for env in dev prod; do
  echo "Окружение $env"
  for app in control-api ssh-gateway worker-agent; do
    ns=cj
    if [[ $app == worker-agent ]]; then ns=execution; fi
    check_release "$app" "deploy/$app" "$ns" -f "deploy/$app/values-$env.yaml"
  done

  cluster="cj-$env-eu"
  for chart in istiod gateway; do
    terraform -chdir="$work/region" console -var-file="$PWD/infra/platform/envs/$env.tfvars" -var="cluster=$cluster" \
      <<< "base64encode(yamlencode(local.$chart))" | tr -d '"' | base64 -d > "$work/$chart-values.yaml"
  done
  check_release istio-base "$charts/base" istio-system
  check_release istiod "$charts/istio-control/istio-discovery" istio-system -f "$work/istiod-values.yaml"
  check_release istio-ingress "$charts/gateway" istio-ingress -f "$work/gateway-values.yaml"
  check_release monitoring "$work/kube-prometheus-stack" monitoring \
    -f "infra/platform/monitoring-values-$env.yaml" --set "prometheus.prometheusSpec.externalLabels.cluster=$cluster"

  for crd in prometheuses servicemonitors podmonitors prometheusrules; do
    grep -Fx "  name: $crd.monitoring.coreos.com" "$work/monitoring.yaml"
  done
  grep -Fx -A2 "kind: Deployment" "$work/monitoring.yaml" | grep -Fx "  name: monitoring-kube-prometheus-operator"
  grep -Fx "kind: Prometheus" "$work/monitoring.yaml"
done
