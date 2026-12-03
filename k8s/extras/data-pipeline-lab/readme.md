# data-pipeline-lab: "Dummy Inventory" lab for Datadog Data Observability

A small, disposable data pipeline used to see what Datadog can observe: Data Streams
Monitoring (Kafka), Data Observability / Jobs Monitoring + Lineage (Airflow through
OpenLineage), APM (Node.js), logs, and optionally Database Monitoring (Postgres).

```
sales-generator (Node.js)  --sales events-->  kafka (topic "sales")
                                                 |
                       Airflow DAG kafka_to_raw  |  every minute, APPENDS
                                                 v
                                      postgres  sales_raw
                                                 |
                    Airflow DAG raw_to_summary   |  every 2 minutes: sum per product,
                                                 |  add onto the summary, delete what was read
                                                 v
                                      postgres  inventory_summary (20 products)
                                                 ^
                       sales-generator (reader loop reads it every 5 s)
```

| File | What |
|---|---|
| [data-pipeline-lab.yaml](data-pipeline-lab.yaml) | **Everything**: namespace, config, 4 Deployments (+ Services). One file. |
| [flags/lab-flags.yaml](flags/lab-flags.yaml) | Copy of just the feature-flag ConfigMap, to change flags without touching the rest. |

Namespace: `data-pipeline-lab`. All data is in `emptyDir` volumes (no PVCs, no StorageClass):
deleting a pod wipes its data, and the pipeline starts over. That is intended.

## Deploy

```bash
# 1. deploy everything
kubectl apply -f k8s/extras/data-pipeline-lab/data-pipeline-lab.yaml

# 2. Datadog API key for Airflow's OpenLineage transport. Put `dd-api-key=<key>` in a
#    git-ignored .env file next to the manifest, then run the script (never prints the key).
#    Airflow waits in CreateContainerConfigError until the secret exists, then starts.
k8s/extras/data-pipeline-lab/deploy-api-key.sh

# 3. watch it come up (Airflow needs ~2-3 minutes: it pip-installs the OpenLineage provider)
kubectl -n data-pipeline-lab get pods -w

# 4. find the two UIs (LoadBalancer IPs come from the Cilium pool)
kubectl -n data-pipeline-lab get svc
#    sales-generator  http://<EXTERNAL-IP>/        the lab's own web UI
#    airflow          http://<EXTERNAL-IP>:8080    login admin / admin
# or, without the LoadBalancers:
kubectl -n data-pipeline-lab port-forward svc/sales-generator 8081:80
kubectl -n data-pipeline-lab port-forward svc/airflow 8080:8080
```

Without the script: `kubectl -n data-pipeline-lab create secret generic dd-api-key --from-literal=api-key=<key>`.

Both DAGs are created unpaused. `kafka_to_raw` runs every minute and `raw_to_summary` every
two, so the right-hand table in the web UI starts moving after about 2-3 minutes.

## Undeploy (and reset)

```bash
kubectl delete -f k8s/extras/data-pipeline-lab/data-pipeline-lab.yaml
# This deletes the namespace, which removes everything in it, including the dd-api-key secret.
# Wait for it to finish before redeploying:
kubectl wait --for=delete namespace/data-pipeline-lab --timeout=180s
```

Pods are not independent, so prefer a full undeploy / deploy. If you do delete a single pod
(e.g. `kubectl -n data-pipeline-lab delete pod -l app=inventory-db`):

* **Postgres**: Airflow's own metadata lives there, so also restart Airflow
  (`kubectl -n data-pipeline-lab rollout restart deploy/airflow`). Kafka keeps its data and
  the consumer offsets, so the pipeline just continues.
* **Kafka**: its offsets restart from 0, and `UNIQUE (kafka_partition, kafka_offset)` on
  `sales_raw` would silently skip new messages whose offsets are still present in RAW. Reset
  Postgres too (or wait for `raw_to_summary` to drain RAW) before expecting new data.

## The web UI (sales-generator)

* **Top:** the current values of the two feature flags.
* **Left:** the last batch sent to Kafka (quantity and message count per product).
* **Right:** what the reader loop last read from `inventory_summary`.

The generator sends 100 messages every second, varied by a random +/-20% each tick
(`SALES_PER_TICK`, `TICK_MS`, `JITTER_PCT` in the Deployment). Each message is just
`{"product": "<name>", "quantity": <1-10>}`.

## Feature flags

| Flag | `"true"` does |
|---|---|
| `BOOST_SALES_100X` | The generator sends 100x more messages per tick (about 10,000 per second). Watch the Kafka backlog grow in Data Streams Monitoring while `kafka_to_raw` (max 50 s per run) catches up. |
| `DROP_HALF_PRODUCTS` | `raw_to_summary` deletes the last 10 products from `inventory_summary`. The right-hand table shrinks to 10 rows, and the DAG logs a `WARNING` for the sales it cannot apply (they are ignored, never a failure). Set it back to `"false"` and the next run puts all 20 back at 0. |

To change a flag, edit [flags/lab-flags.yaml](flags/lab-flags.yaml) and apply it:

```bash
kubectl apply -f k8s/extras/data-pipeline-lab/flags/lab-flags.yaml
```

No pod restarts. The kubelet refreshes the mounted ConfigMap in about a minute, and the
generator and the DAGs re-read the files every cycle.

> Re-applying `data-pipeline-lab.yaml` resets both flags to `"false"` (it contains the
> same ConfigMap). The flags file lives in a subfolder so an ArgoCD Application pointed
> at this folder will not include (and fight with) it.

## What to look at in Datadog

Everything is tagged `env:homelab`. Services: `sales-generator`, `kafka`, `airflow`,
`inventory-db` (unified service tagging labels on every Deployment and pod template, so
redeploying lands on the same services).

| Where | What you should see |
|---|---|
| **APM / Service Map** | `sales-generator` (auto-instrumented by the cluster's Single Step Instrumentation) with its Postgres and Kafka calls. |
| **Data Streams Monitoring** | `sales-generator` producing to topic `sales`. The consumer hop (`airflow`, DAG `kafka_to_raw`) appears because that one task patches `confluent-kafka` with `ddtrace` (see below). |
| **Data Observability -> Jobs Monitoring** | DAG runs of `kafka_to_raw` and `raw_to_summary`, with the task breakdown, from OpenLineage events. |
| **Data Observability -> Lineage** | `kafka://kafka:9092 sales` -> `inventory.public.sales_raw` -> `inventory.public.inventory_summary`. |
| **Logs** | Container logs of all four apps (`containerCollectAll` is already on). |

### Reading the raw OpenLineage events

Airflow uses a *composite* OpenLineage transport: events go to Datadog **and** are printed
to the task log. In the Airflow UI open a DAG run -> a task -> **Logs** and look for the JSON
events. Things worth finding in them:

* `inputs` / `outputs` with `schema` facets (the datasets);
* `job.facets.sql` (the SQL of `summarize` / `purge_raw`) and `sourceCode` (the Python tasks);
* `run.facets.airflow` (full task parameters, `include_full_task_info`) and the debug facet;
* `run.facets.labFeatureFlags`: the **custom facet** with the feature-flag values at the time
  of the run (`lab_facets.py`). Datadog may not render custom facets in the UI; the console
  copy is the place to see it.

The OpenLineage settings are the `OPENLINEAGE__*`, `OPENLINEAGE_NAMESPACE` and
`AIRFLOW__OPENLINEAGE__*` environment variables of the `airflow` Deployment, each commented.
Uncomment `OPENLINEAGE_CLIENT_LOGGING=DEBUG` there for verbose client logs.

### Why Airflow and Postgres have no Datadog tracer (Kafka does)

Airflow and Postgres carry the pod label `admission.datadoghq.com/enabled: "false"`, which
turns off the Datadog admission controller's mutation (and so SSI tracer injection) for that
pod. Airflow is observed through OpenLineage, with one exception: `ddtrace` is installed and the
`kafka_to_raw` task patches `confluent-kafka` (`patch(kafka=True)`, env `DD_DATA_STREAMS_ENABLED`),
so DSM sees Airflow as the Kafka consumer. The agent still tags those pods' metrics and logs from their
`tags.datadoghq.com/*` labels.

Kafka **is** instrumented: SSI attaches the Java tracer to the broker (via
`JAVA_TOOL_OPTIONS`). Kafka metrics and consumer lag come from the `kafka_consumer`
Autodiscovery check annotated on the pod. To opt Kafka out again, add the label back.

## Enable Database Monitoring later

Everything DBM needs on the Postgres side is already there (`datadog` user,
`pg_stat_statements`, `datadog.explain_statement()`). Only the Autodiscovery annotation is
off. In `data-pipeline-lab.yaml`, under the `inventory-db` Deployment's pod template,
uncomment the `ad.datadoghq.com/postgres.checks` block, then:

```bash
kubectl apply -f k8s/extras/data-pipeline-lab/data-pipeline-lab.yaml   # resets the flags, see above
```

The pod rolls (and starts empty, which is fine here). The container must keep the name `postgres`.

## Resources and placement

Requests are about 1.9 GiB of memory in total (limits about 4.5 GiB):
Kafka 512Mi/1Gi, Postgres 256Mi/1Gi, Airflow 1Gi/2Gi, sales-generator 128Mi/512Mi.
Kafka and Airflow carry a *soft* node affinity for `talos-worker-1` (worker-3 is tight on
memory). Delete that `affinity` block when there is more capacity. Under `BOOST_SALES_100X`
the Kafka (1Gi) and Postgres (2Gi) `emptyDir`s are size-limited and Kafka retention is capped
at 256 MiB, so an overloaded pod is evicted and comes back clean rather than filling the node.

## Troubleshooting

| Symptom | Check |
|---|---|
| `airflow` pod stuck in `CreateContainerConfigError` | The `dd-api-key` secret does not exist yet (deploy step 2). |
| `airflow` not Ready after 3-4 minutes | `kubectl -n data-pipeline-lab logs deploy/airflow`: pip install of the provider / egress to PyPI. |
| Right table never changes | Both DAGs unpaused and green in the Airflow UI? `kafka_to_raw` log shows the consumed count. |
| Nothing in Data Observability | Airflow log shows the OpenLineage events but the Datadog org does not show jobs: check the API key and that Data Observability: Jobs Monitoring is enabled for the org. |
| Flag change has no effect | Wait ~1 minute; confirm with `kubectl -n data-pipeline-lab get cm lab-flags -o yaml`. |
