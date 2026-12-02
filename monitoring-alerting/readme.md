# Goal 

A general guide to integrate alerting and monitoring for Kasten 

# 3 use case 

We usually identify 3 common use case : 

- You're cluster is Openshift then you should leverage [the existing monitoring stack on openshift](./openshift.md)
- You already have a central monitoring stack that support Prometheus format then [you should leverage the kasten remote write support](https://www.veeam.com/kb4797). You can also check this [excellent blog article on remote_write](https://veeamkasten.dev/observability-series-1-prometheus-remote-writes) 
- You have nothing then you should enable the [prometheus community stack](./community.md)

Your monitoring tool does not speak Prometheus (Splunk, Zabbix, BMC Helix...)? See
[Kasten alerting without Prometheus](./non-prometheus/readme.md): a CronJob that evaluates
the same rules on the Kasten Prometheus and prints the firing alerts as JSON for your tool.