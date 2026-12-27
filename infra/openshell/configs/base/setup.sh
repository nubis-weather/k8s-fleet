#!/bin/sh
# Sets up the gateway's database for the agents. Each step can run again: it
# creates what is missing and updates the profiles and the GHCR token.
#   setup.sh profiles   the workspace and its provider profiles
#   setup.sh providers  the providers, which an agent attaches to its sandboxes
set -eu

case "$(uname -m)" in
  aarch64) arch=aarch64 sum="${SHA256_ARM64}" ;;
  x86_64) arch=x86_64 sum="${SHA256_AMD64}" ;;
esac
cd /tmp
wget -q -O openshell.tar.gz "https://github.com/ai-openshell/openshell/releases/download/v${VERSION}/openshell-${arch}-unknown-linux-musl.tar.gz"
echo "${sum}  openshell.tar.gz" | sha256sum -c -
tar -xzf openshell.tar.gz

export HOME=/tmp XDG_CONFIG_HOME=/tmp/config OPENSHELL_WORKSPACE="${WORKSPACE}"
mkdir -p "${XDG_CONFIG_HOME}/openshell/gateways/cluster"
ln -s /tls "${XDG_CONFIG_HOME}/openshell/gateways/cluster/mtls"
os() { /tmp/openshell "$@"; }
os gateway add https://openshell.openshell.svc.cluster.local:8080 --local --name cluster

# Gives the App to the provider github, whose token the gateway then renews.
# Doing it again withdraws the token from the running sandboxes, so the
# provider's config names the App it has, by a hash of its Secret. A lookup that
# fails says nothing about the provider or its App, so it fails the Job.
github() {
  cd /github-app
  exists="" current=""
  providers="$(os provider list)" || exit 1
  if echo "${providers}" | grep -q "^github "; then
    exists=true
    provider="$(os provider get github)" || exit 1
    current="$(echo "${provider}" | grep -o "app_[0-9a-f]*" || true)"
  fi
  if [ ! -s private_key ]; then
    echo "The Secret github-app is empty: no provider github."
    [ -n "${exists}" ] || return 0
    # The gateway drops the token and the key, also when a sandbox still holds
    # the provider and it cannot be deleted. This must not fail unnoticed, so
    # it fails the Job, which Flux then runs again. An empty value removes the
    # App from the config.
    [ -z "${current}" ] || os provider update github --config "${current}=" || exit 1
    os provider refresh delete github --credential-key GITHUB_TOKEN || exit 1
    os provider delete github
    return
  fi
  for key in client_id installation_id repository_ids permissions; do
    [ -s "${key}" ] || { echo "The Secret github-app has no ${key}."; return 1; }
  done
  app="app_$(cat client_id installation_id repository_ids permissions private_key | sha256sum | cut -c1-16)"
  [ -n "${exists}" ] ||
    os provider create --name github --type github --runtime-credentials || return
  if [ "${current}" = "${app}" ]; then
    echo "The provider github has this App."
    return
  fi
  # Forget the App before replacing it, so that a failure is not taken for it.
  if [ -n "${current}" ]; then
    os provider update github --config "${current}=" || return
  fi
  GITHUB_APP_KEY="$(cat private_key)" os provider refresh configure github \
    --credential-key GITHUB_TOKEN --strategy github-app-installation \
    --material "client_id=$(cat client_id)" --material "installation_id=$(cat installation_id)" \
    --material "repository_ids=$(cat repository_ids)" --material "permissions=$(cat permissions)" \
    --secret-material-env private_key=GITHUB_APP_KEY || return
  os provider refresh rotate github --credential-key GITHUB_TOKEN || return
  os provider update github --config "${app}=current"
}

# Gives the token to the provider ghcr. Doing it again is harmless: the update
# reaches only the sandboxes created after it.
ghcr() {
  exists="" token=""
  providers="$(os provider list)" || exit 1
  if echo "${providers}" | grep -q "^ghcr "; then
    exists=true
  fi
  if [ -e /ghcr-token/token ]; then
    token="$(cat /ghcr-token/token)" || return
  fi
  if [ -z "${token}" ]; then
    echo "The Secret ghcr-token is empty: no provider ghcr."
    [ -n "${exists}" ] || return 0
    if os provider delete ghcr; then
      return
    fi
    # A provider that a sandbox still holds cannot be deleted, nor left without
    # a token, since its profile requires one: a word that is no token replaces
    # it. The sandbox keeps the token until it is deleted. A failure here would
    # leave the token in the gateway unnoticed, so it fails the Job, which Flux
    # then runs again.
    os provider update ghcr --credential GHCR_TOKEN=withdrawn || exit 1
    echo "The token is withdrawn from the gateway. A sandbox still holds the provider ghcr and keeps the token until it is deleted."
    return 1
  fi
  # The CLI reads the token from the variable the credential is named after.
  if [ -n "${exists}" ]; then
    GHCR_TOKEN="${token}" os provider update ghcr --credential GHCR_TOKEN
  else
    GHCR_TOKEN="${token}" os provider create --name ghcr --type ghcr --credential GHCR_TOKEN
  fi
}

case "$1" in
  profiles)
    os workspace list | grep -q "^${WORKSPACE} " || os workspace create --name "${WORKSPACE}"
    for id in ghcr github registries; do
      if os profile export "${id}" -o yaml >current.yaml 2>/dev/null; then
        # An update names the version it replaces.
        { cat "/setup/${id}.yaml"; grep "^resource_version:" current.yaml; } >new.yaml
        os profile update "${id}" --file new.yaml
      else
        os profile import --file "/setup/${id}.yaml"
      fi
    done
    ;;
  providers)
    os provider list | grep -q "^registries " || os provider create --name registries --type registries
    # An App or a token that is missing or does not work is reported and does
    # not fail the Job, since the cluster's infra waits for it.
    github || echo "WARNING: the provider github is not set up, see above."
    ghcr || echo "WARNING: the provider ghcr is not set up, see above."
    os provider list
    ;;
esac
