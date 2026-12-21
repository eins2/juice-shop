name: juice-shop-ci

on:
  push:
    branches: [master]
  workflow_dispatch:

# OIDC: GitHub stellt pro Lauf ein kurzlebiges Token aus, kein gespeichertes Passwort nötig
permissions:
  id-token: write
  contents: read

env:
  JF_HOST: trial8iogmp.jfrog.io
  NPM_REPO: juiceshop-npm-virtual
  DOCKER_REPO: juiceshop-docker-virtual
  PROD_REPO: juiceshop-docker-prod-local
  IMAGE: trial8iogmp.jfrog.io/juiceshop-docker-virtual/juice-shop

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout
        uses: actions/checkout@v4

      - name: Setup Node.js
        uses: actions/setup-node@v4
        with:
          node-version: 24

      # Setzt automatisch Build-Name (= Workflow-Name) und Build-Nummer (= Run-Nummer)
      - name: Setup JFrog CLI (OIDC)
        id: jfrog
        uses: jfrog/setup-jfrog-cli@v4
        env:
          JF_URL: ${{ vars.JF_URL }}
        with:
          oidc-provider-name: github-oidc
          disable-auto-build-publish: true

      # Alle npm-Pakete (auch die des Frontends) kommen ausschließlich über Artifactory
      - name: Configure npm to resolve via JFrog
        run: |
          jf npm-config --repo-resolve "$NPM_REPO" --global=false
          npm config set registry "https://${JF_HOST}/artifactory/api/npm/${NPM_REPO}/"
          npm config set "//${JF_HOST}/artifactory/api/npm/${NPM_REPO}/:_authToken" "${{ steps.jfrog.outputs.oidc-token }}"

      # 1. Compile: Abhängigkeiten installieren, Frontend + Server bauen (postinstall)
      - name: Install dependencies & compile
        run: jf npm ci

      # 2. Tests (bestehende Unit-Tests des Servers)
      - name: Run tests
        run: npm run test:server

      # 3. Docker-Image bauen – Basis-Images über Artifactory
      - name: Login to JFrog Docker registry
        uses: docker/login-action@v3
        with:
          registry: ${{ env.JF_HOST }}
          username: ${{ steps.jfrog.outputs.oidc-user }}
          password: ${{ steps.jfrog.outputs.oidc-token }}

      - name: Build Docker image
        run: |
          docker build \
            --secret id=npmrc,src=$HOME/.npmrc \
            --build-arg REGISTRY="${JF_HOST}/${DOCKER_REPO}" \
            -t "${IMAGE}:${{ github.run_number }}" .

      - name: Push image to Artifactory (with build-info)
        run: jf docker push "${IMAGE}:${{ github.run_number }}"

      # Traceability: Umgebung + Git-Commit an den Build hängen und Build-Info veröffentlichen
      - name: Publish build-info
        run: |
          jf rt build-collect-env
          jf rt build-add-git
          jf rt build-publish

      # Quality Gate: Xray prüft den Build gegen die Policies/Watches
      - name: Xray build scan (quality gate)
        run: jf build-scan --vuln --fail=true

      # Xray-Scan des Images als JSON (Deliverable 3)
      - name: Export Xray scan (JSON)
        if: always()
        run: jf docker scan "${IMAGE}:${{ github.run_number }}" --vuln --format=json > xray-scan.json || true

      - name: Upload scan result
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: xray-scan
          path: xray-scan.json

      # Nur wenn das Quality Gate bestanden ist: Promotion nach prod
      - name: Promote build to prod
        run: |
          jf rt build-promote "$JFROG_CLI_BUILD_NAME" "$JFROG_CLI_BUILD_NUMBER" "$PROD_REPO" \
            --status=released --copy=true
