{{/*
Licensed under the Apache License, Version 2.0 (the "License");
*/}}

{{- define "swift.bin.bootstrap" }}
#!/bin/bash
set -ex

echo "Swift bootstrap started"

# Wait for Swift proxy to be ready
SWIFT_ENDPOINT={{ tuple "object_store" "internal" "api" . | include "helm-toolkit.endpoints.keystone_endpoint_uri_lookup" }}
echo "Waiting for Swift endpoint at ${SWIFT_ENDPOINT}..."
count=0
while ! curl -s -o /dev/null -w '%{http_code}' "${SWIFT_ENDPOINT}/healthcheck" | grep -q "200"; do
    if [ $count -ge 60 ]; then
        echo "Timeout waiting for Swift endpoint"
        exit 1
    fi
    echo "Waiting for Swift endpoint..."
    sleep 5
    count=$((count+1))
done

echo "Swift endpoint is healthy"

# Run any custom bootstrap script
{{ .Values.bootstrap.script | default "" }}

echo "Swift bootstrap complete"
{{- end }}
