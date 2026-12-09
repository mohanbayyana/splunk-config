# splunk-config
Splunk configuration as code for my lab.
- deployment-apps/ -> forwarders (inputs, outputs)
- cluster-apps/    -> indexers (indexes, parsing)
- search-apps/     -> search heads (roles, HEC, dashboards)
Secrets (passwords, HEC token values) are never stored here.
