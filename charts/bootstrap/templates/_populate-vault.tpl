{{- define "bootstrap.populate-vault" }}
  - name: populate-vault
    inputs:
      parameters:
      - name: vault-address
        value: http://vault.vault.svc
      - name: vault-token
        value: meshlab123
    script:
      image: ghcr.io/h0tbird/meshlab/toolbox:latest
      command: [sh]
      env:
        - name: VAULT_ADDR
          value: {{`"{{inputs.parameters.vault-address}}"`}}
        - name: VAULT_TOKEN
          value: {{`"{{inputs.parameters.vault-token}}"`}}
      source: |
        set -x

        # This task is a DAG root and races the `vault` Argo CD sync, so the
        # server (and even its Service) may not exist yet. Bounded so a Vault
        # that never comes up fails the task instead of hanging the workflow.
        i=0
        while ! vault status >/dev/null 2>&1; do
          i=$((i + 1))
          if [ "${i}" -gt 300 ]; then
            echo "vault did not become ready after 300s" >&2
            exit 1
          fi
          sleep 1
        done

        # One root CA for all the cells
        vault secrets list | grep -q "mesh" || {
          vault secrets enable --path "mesh" \
          -description "PKI for the mesh" pki
          vault secrets tune -max-lease-ttl=87600h "mesh"
          vault write -field=certificate "mesh/root/generate/internal" \
          common_name="mesh" ttl=87600h > /dev/null
          vault write "mesh/config/urls" \
             issuing_certificates="${VAULT_ADDR}/v1/mesh/ca" \
             crl_distribution_points="${VAULT_ADDR}/v1/mesh/crl"
        }

        # Create a policy for cert-manager to issue intermediate CAs
        vault policy list | grep -q "mesh-cert-manager" || {
        vault policy write "mesh-cert-manager" - << EOF
        path "mesh/root/sign-intermediate" {
          capabilities = ["create", "read", "update"]
        }
        path "mesh/intermediate/set-signed" {
          capabilities = ["create", "update"]
        }
        path "mesh/roles/ica" {
          capabilities = ["read"]
        }
        EOF
        }

        # Create an AppRole for cert-manager to issue intermediate CAs
        vault auth list | grep -q 'approle' || {
          vault auth enable approle
          vault write "auth/approle/role/mesh-cert-manager" \
            secret_id_ttl=0 \
            token_num_uses=0 \
            token_ttl=0 \
            token_max_ttl=0 \
            secret_id_num_uses=0 \
            token_policies="mesh-cert-manager"
        }

        # Get the cert-manager's RoleID
        ROLE_ID=$(
          vault read -format json \
          "auth/approle/role/mesh-cert-manager/role-id" | \
          jq -r '.data.role_id'
        )

        # Get the cert-manager's SecretID
        SECRET_ID_B64=$(
          vault write -format json \
          -f "auth/approle/role/mesh-cert-manager/secret-id" | \
          jq -r '.data.secret_id' | base64 -w0
        )

        # Patch the istio-issuers ApplicationSet with the RoleID and SecretID
        kubectl -n argocd patch applicationset istio-issuers --type merge \
        --patch "$(cat - << EOF
        spec:
          template:
            spec:
              source:
                helm:
                  valuesObject:
                    roleID: ${ROLE_ID}
                    secretID: ${SECRET_ID_B64}
        EOF
        )"
{{- end }}
