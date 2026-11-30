#!/usr/bin/env bash
# Static validation of the AWS stack (no AWS account or credentials needed):
#   1. terraform fmt -check, init -backend=false, validate
#   2. Trivy misconfiguration scan of the Terraform (fail on HIGH/CRITICAL)
#   3. helm lint + template of the bootstrap chart, kubeconform incl. CRDs
#   4. the app chart rendered with the AWS parameters (external DB, ClusterIP)
source "$(dirname "$0")/lib.sh"
require_cmd terraform
require_cmd helm
require_cmd docker

AWS_DIR="$ROOT/infrastructure/aws"
TRIVY_IMAGE=aquasec/trivy:0.67.2
KUBECONFORM_IMAGE=ghcr.io/yannh/kubeconform:v0.7.0
out="$ROOT/.local/aws"
rm -rf "$out"
mkdir -p "$out"

terraform -chdir="$AWS_DIR" fmt -check -recursive
ok "terraform fmt"
terraform -chdir="$AWS_DIR" init -backend=false -input=false >"$out/init.log"
terraform -chdir="$AWS_DIR" validate -no-color
ok "terraform validate"

# Module internals are scanned too; findings we accept are listed with reasons
# in infrastructure/aws/.trivyignore.yaml.
docker run --rm -v "$AWS_DIR:/src:ro" "$TRIVY_IMAGE" config --quiet --skip-dirs /src/.terraform \
  --severity HIGH,CRITICAL --exit-code 1 --ignorefile /src/.trivyignore.yaml /src
ok "Trivy config scan: 0 unaccepted HIGH/CRITICAL"

helm lint --strict "$AWS_DIR/bootstrap-chart" >/dev/null
helm template bootstrap "$AWS_DIR/bootstrap-chart" --namespace argocd >"$out/bootstrap.yaml"
ok "helm lint + template: bootstrap chart ($(grep -c '^kind:' "$out/bootstrap.yaml") objects)"

for env in dev prod; do
  helm template release-notes "$ROOT/helm/release-notes" --namespace "$env" \
    -f "$ROOT/gitops/environments/$env/values.yaml" -f "$ROOT/gitops/environments/$env/image.yaml" \
    --set image.tag=validate \
    --set database.external.host="release-notes-$env.example.eu-west-1.rds.amazonaws.com" \
    --set database.external.sslMode=require --set service.type=ClusterIP \
    >"$out/app-aws-$env.yaml"
done
ok "app chart renders with AWS parameters (dev, prod)"

docker run --rm -v "$out:/manifests:ro" "$KUBECONFORM_IMAGE" -strict -summary \
  -kubernetes-version 1.33.0 -schema-location default \
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
  /manifests/bootstrap.yaml /manifests/app-aws-dev.yaml /manifests/app-aws-prod.yaml
ok "AWS manifests valid against Kubernetes 1.33 schemas (incl. Argo CD and External Secrets CRDs)"
