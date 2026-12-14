# devops-task

A small web service, taken from source code to a deployed and monitored state: container, CI/CD with security gates, AWS infrastructure as code, Kubernetes, observability, and a server health script.

**To see it working in two minutes:**

```bash
git clone https://github.com/faiaz111/devops-task.git && cd devops-task
sed "s|^GRAFANA_ADMIN_PASSWORD=.*|GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 12)|" .env.example > .env
docker compose up -d --build --wait
scripts/traffic.sh 120 20          # two minutes of traffic, 20% errors
grep GRAFANA_ADMIN_PASSWORD .env   # log in at http://localhost:3000 as admin
```

| | |
|---|---|
| App | Python 3.14, FastAPI. `/`, `/health`, `/metrics` |
| Image | `ghcr.io/faiaz111/devops-task`, amd64 and arm64. **29.6 MB compressed, 98 MB on disk**, 0 known vulnerabilities when it was built |
| Pipeline | [Workflow runs](https://github.com/faiaz111/devops-task/actions) |
| AWS | Staging was created with Terraform and deployed by the pipeline on a real account: [log](docs/evidence/aws-staging.txt). Production uses the same code with larger settings and was not applied. [Details](#what-was-tested-and-what-was-not) |

**Contents:** [Architecture](#architecture) · [Run it locally](#run-it-locally) · [Tests](#tests) · [Observability](#observability) · [Pipeline](#cicd-pipeline) · [AWS](#aws-with-terraform) · [Kubernetes](#kubernetes) · [Health script](#server-health-script) · [Design decisions](#design-decisions) · [Deployment and rollback](#deployment-and-rollback-strategy) · [Security](#security-considerations) · [Cost](#monthly-aws-cost) · [Improvements](#what-i-would-improve-with-more-time) · [AI tools](#use-of-ai-tools)

## Architecture

### From commit to production

```mermaid
flowchart TB
  pr[Pull request] --> lint["Lint"] & test["Unit tests<br/>coverage of at least 90%"] & scan["Image build, Trivy scan,<br/>rollback test"] & iac["Terraform, Kubernetes and<br/>monitoring stack tests"]
  lint & test & scan & iac --> merge["Merge to main<br/>(the same checks run again)"]
  merge --> build["Build for amd64 and arm64"]
  build --> ghcr[("GHCR<br/>version tag + commit tag")]
  ghcr --> sign["Scan again, SBOM,<br/>sign with Cosign"]
  sign -->|"OIDC, no stored keys"| ssm["AWS SSM runs deploy.sh<br/>staging first, then production"]
  ssm --> ec2["EC2: start the new container"]
  ec2 --> check{"/health OK?"}
  check -->|yes| live[New version serves traffic]
  check -->|no| old[Previous container starts again]
  live -.->|container logs| cw[CloudWatch Logs]
```

### Kubernetes

```mermaid
flowchart LR
  user[User] --> ing["Ingress: only / and /health"]
  ing --> svc[Service] --> p1[Pod] & p2[Pod]
  cm[ConfigMap] -.-> p1 & p2
  sec["Secret: METRICS_TOKEN"] -.-> p1 & p2
  ms[metrics-server] --> hpa["HPA: 2 to 6 pods at 70% CPU"] --> dep[Deployment]
  dep -->|"rolling update: +1 new, then -1 old"| p1 & p2
```

### Observability

```mermaid
flowchart LR
  app[App] -->|/metrics| prom[Prometheus]
  node["Node Exporter: the host"] --> prom
  cad["cAdvisor: the containers"] --> prom
  logs["Output of all containers"] --> alloy[Grafana Alloy] --> loki[Loki]
  app -->|traces, OTLP| alloy --> tempo[Tempo]
  prom -->|alerts| am[Alertmanager] --> chat[Slack or Discord]
  prom --> graf[Grafana]
  loki --> graf
  tempo --> graf
  graf -->|"port 3000, the only open port"| you[You]
```

## Run it locally

**You need** Docker with Compose 2.24 or newer, on Linux, macOS or Windows with WSL 2. The scripts also use `curl`, `jq` and `openssl`. Give Docker at least 4 GB of memory.

**Only the app:**

```bash
docker compose -f docker-compose.yml up -d --build --wait
curl http://localhost:8080/          # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0-local"}
curl http://localhost:8080/health
curl http://localhost:8080/metrics
```

**The app and the monitoring stack:**

```bash
cp .env.example .env                 # then set GRAFANA_ADMIN_PASSWORD in .env
docker compose up -d --build --wait  # .env adds docker-compose.monitoring.yml
scripts/check-stack.sh               # tests metrics, logs, traces and every dashboard query
```

Open <http://localhost:3000>, log in with the user and password from `.env`, and the Application dashboard opens. The links at the top lead to Host and Containers.

If a port is taken, change `APP_HOST_PORT` or `GRAFANA_HOST_PORT` in `.env`. To stop and delete all data: `docker compose down -v`.

**Settings of the app**, all from environment variables. A wrong value stops the app at startup.

| Variable | Default | Meaning |
|---|---|---|
| `PORT` | `8080` | |
| `LOG_LEVEL` | `INFO` | `DEBUG`, `INFO`, `WARNING` or `ERROR` |
| `APP_ENV` | `local` | Name of the environment, shown in logs and metrics |
| `METRICS_TOKEN` | empty | When set, `/metrics` needs `Authorization: Bearer <token>` |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | empty | When set, traces are sent there |
| `ENABLE_FAULT_ROUTES` | `false` | Adds `/simulate/error` and `/simulate/slow`. On in Compose only |

## Tests

```bash
python3.14 -m venv .venv && . .venv/bin/activate
pip install --require-hashes -r requirements-dev.txt
pytest --cov                                         # app and health script (Linux)

docker build -t hello-devops:local .
tests/test_deploy.sh hello-devops:local              # deployment, automatic and manual rollback

terraform -chdir=terraform init -backend=false && terraform -chdir=terraform test
```

The alert rules have unit tests too: [alerts.test.yml](monitoring/prometheus/alerts.test.yml). CI runs everything on this page except the Kubernetes demo and the AWS deployment.

## Observability

### Dashboards

They are files in [monitoring/grafana/dashboards](monitoring/grafana/dashboards), and Grafana loads them at startup. To change one, edit it in Grafana, export the JSON and commit it.

**Application:** request rate, error rate, latency, and the logs next to them

![Application dashboard](docs/images/dashboard-application.png)

**Host:** CPU, memory, disk and network

![Host dashboard](docs/images/dashboard-host.png)

**Containers:** CPU and memory, also relative to the limit of each container

![Containers dashboard](docs/images/dashboard-containers.png)

### "An error spike appears on the Application dashboard. How do you find the cause?"

Try it: `scripts/traffic.sh 300 20`. After about three minutes, `HighErrorRate` fires.

1. **How bad is it, and since when?** The *Error rate* panel shows the start time and the share of failed requests. Drag over the spike, and every panel zooms to that period.
2. **Which part fails?** *Request rate by path* shows whether one path or all of them are affected. Here only `/simulate/error` grows.
3. **What is the error?** The *Error logs* panel below shows the same period: `unhandled error: GET /simulate/error  RuntimeError: simulated failure`. Open a line to see the full stack trace.
4. **What happened in that request?** The opened line has a `trace_id` and an **Open trace** link. The trace shows the status and duration of exactly this request. Here it has a single step. With a database or other services behind the app, it would show which of them was slow or failed.

   ![Trace of a failed request](docs/images/trace.png)

5. **Is it the code or the machine?** If the errors have no clear message, open the Containers dashboard (was the memory limit reached?) and the Host dashboard (is the disk or CPU full?) for the same period.
6. **Was it a release?** The *Version* panel and the `version` field in each log line show which version is running. If the errors began with a deployment, roll back first and investigate later.

### Alerts

Rules: [alerts.yml](monitoring/prometheus/alerts.yml). A threshold says *what* is a problem, and `for` says how long it must last before someone is disturbed. Set `ALERT_WEBHOOK_URL` in `.env` to receive the alerts in Slack or Discord, then run `docker compose up -d --force-recreate alertmanager`. Without it, Alertmanager logs a delivery error for each alert, and the alerts are still visible in Grafana.

| Alert | Fires when | Why this threshold | Why this duration |
|---|---|---|---|
| `AppDown` | No answer on `/metrics` | There is nothing in between: it answers or it does not | 1 min: four missed scrapes. A restart takes seconds and should not wake anyone |
| `HighErrorRate` | Over 5% of requests fail, with more than 0.1 requests/s | A few errors are normal, one in twenty is not. The minimum traffic prevents one failed request at night from counting as 100% | 2 min, on top of a 5-minute average that already smooths short peaks |
| `HighLatency` | p95 over 500 ms | Normal p95 is below 20 ms, and people notice delays from about half a second | 5 min: slow is less urgent than broken |
| `HostDiskFilling` | A disk over 80% | Leaves time to react before 100%, when databases and logs stop | 10 min: builds and log rotation use space for a short time |
| `HostMemoryLow` | Over 90% used | Counts `MemAvailable`, so the file cache is not a false alarm | 5 min |
| `ContainerMemoryNearLimit` | Over 85% of its limit | At 100% the kernel kills the container. 85% leaves time to look | 5 min: garbage collection needs a chance to free memory |
| `MonitoringTargetDown` | A part of the stack is not scraped | Without it, missing data looks like good news | 5 min: not urgent |

The memory limit alert already proved useful: while I was testing, the Containers dashboard showed Grafana at 100% of its 512 MB, so its limit is now 1 GB.

### Log labels

Loki creates one stream per combination of label values. Many streams make it slow, so a label must have few possible values.

| Field | Stored as | Why |
|---|---|---|
| `service`, `container` | Label | About ten values. Nearly every search starts with them |
| `level` | Label | Four values |
| `method`, `path`, `status` | Structured metadata | Can be filtered just as easily: `{service="app"} \| path="/" \| status="500"`. As labels, they would multiply the number of streams |
| `trace_id` | Structured metadata | Different for every request. As a label, it would create a stream per request |
| Everything else | In the log line | `{service="app"} \| json \| duration_ms > 100` |

The metrics follow the same idea: requests to unknown URLs are counted under the single path `unmatched`, so a scanner cannot create thousands of time series.

**How long data is kept:** metrics 15 days or 5 GB, logs 7 days, traces 3 days.

### Host access

Only Grafana and the app have a port on the host. The other services are on a Docker network without a route to the outside, and all capabilities are dropped except for cAdvisor. Three services need to see the host:

| Service | Gets | Why | Risk |
|---|---|---|---|
| Node Exporter | Seven files from `/proc`, `/sys` and `/`, all read-only | CPU, memory, disk and network numbers | It could read files on the host that are readable by everyone. It runs as `nobody`, and does not get the process list: no `pid: host`, and not all of `/proc` |
| cAdvisor | `/`, `/sys`, `/var/lib/docker`, `/var/run`, all read-only | Memory and CPU of each container, and its name from Docker | Runs as root and can reach the Docker socket. Not `privileged` |
| Alloy | The Docker socket | Finds containers and reads their logs | **The socket is equal to root on the host, and `:ro` does not change that.** In production I would put a proxy in front that allows only reading containers and logs |

Why Node Exporter mounts `/proc/1/net`: inside a container, `/proc/net` shows the network of that container. The view of process 1 of the host contains the real network cards. The usual alternative, host networking, would open port 9100 on the host.

## CI/CD pipeline

| Workflow | Runs on | Does |
|---|---|---|
| [ci.yml](.github/workflows/ci.yml) | Pull requests, and before each release | Lint, tests with coverage, image build and scan, rollback test, Terraform, Kubernetes, the whole monitoring stack |
| [release.yml](.github/workflows/release.yml) | Merge to `main` | CI → build for two architectures → scan → SBOM → sign → staging → production |
| [deploy.yml](.github/workflows/deploy.yml) | Called by a release, or by hand | Verify the signature → deploy through SSM → smoke test → roll back on failure |

**Security gate:** a CRITICAL vulnerability stops the pipeline. HIGH findings are listed on the summary page of the run, because many of them have no fix yet and would block every release.

**Tags:** each release gets `1.0.<run number>` and `sha-<commit>`. There is no `latest`. `major.minor` comes from the file [VERSION](VERSION). Servers receive the digest (`@sha256:...`), which cannot be moved to another image.

**Check a signature yourself:**

```bash
cosign verify ghcr.io/faiaz111/devops-task:1.0.1 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/faiaz111/devops-task/.github/workflows/release.yml@refs/heads/main
```

### Secrets and variables

**No keys or passwords need to be configured.** The registry login uses the token that GitHub creates for each run. AWS access uses OIDC: GitHub proves which repository and environment a job belongs to, and AWS returns credentials that are valid for one hour.

| Name | Where | Value |
|---|---|---|
| `DEPLOY_ENVIRONMENTS` | Repository variable | `staging`, `production` or `staging,production`. Empty: publish only, do not deploy |
| `AWS_REGION` | Variable of each GitHub environment | Terraform prints the commands that set both |
| `AWS_ROLE_ARN` | Secret of each GitHub environment | Not usable on its own. It is a secret because it contains the account number, and the logs of a public repository are public |

## AWS with Terraform

| Path | Contents |
|---|---|
| [terraform/bootstrap](terraform/bootstrap) | Once per AWS account: state bucket, trust in GitHub |
| [terraform](terraform) | The server, its permissions and logs, and the deployment command |
| [terraform/envs](terraform/envs) | The differences between staging and production |

**You need** Terraform 1.11 or newer, the AWS CLI with administrator access to a test account, and the GitHub CLI.

```bash
# 1. Once per account
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap apply
BUCKET=$(terraform -chdir=terraform/bootstrap output -raw state_bucket)

# 2. Each environment. Replace staging with production for the other one
cd terraform
export TF_VAR_github_sub_prefix=$(gh api repos/faiaz111/devops-task/actions/oidc/customization/sub --jq .sub_claim_prefix)
export TF_VAR_initial_image_tag=1.0.1
terraform init -reconfigure -backend-config=envs/staging.s3.tfbackend -backend-config="bucket=$BUCKET"
terraform plan  -var-file=envs/staging.tfvars -out=staging.tfplan
terraform apply staging.tfplan
curl "$(terraform output -raw app_url)/health"       # the first boot takes one to two minutes

# 3. Connect the pipeline
terraform output -raw github_setup_commands          # run the commands that this prints
gh variable set DEPLOY_ENVIRONMENTS --body staging

# 4. Delete it again
terraform destroy -var-file=envs/staging.tfvars
```

The bootstrap bucket is protected with `prevent_destroy`. To delete it, remove that line and empty the bucket first.

The server has no SSH. For a shell: `aws ssm start-session --target <instance id>`. The app logs are in the CloudWatch log group `/hello-devops/<environment>`, kept for 7 days in staging and 30 in production.

### What was tested, and what was not

| | Tested how |
|---|---|
| Configuration, security rules | `terraform test` and Trivy, in CI |
| Bootstrap and staging: apply, first boot, SSM, logs, permissions | On a **real AWS account**: [log](docs/evidence/aws-staging.txt), [plan](docs/evidence/aws-staging-plan.txt) |
| Deployment by the pipeline, manual rollback, a chosen version | On the real staging server: [deployment](https://github.com/faiaz111/devops-task/actions/runs/49249033514), [rollback](https://github.com/faiaz111/devops-task/actions/runs/49249923251) |
| Automatic rollback | On the real staging server, with an image for the wrong CPU that was sent to the SSM document by hand. Also in CI, with real containers: [test](tests/test_deploy.sh) |
| Build, scan, signature, publishing | Real runs: [Release workflow](https://github.com/faiaz111/devops-task/actions/workflows/release.yml) |
| Production | The same Terraform code as staging, with its own [settings](terraform/envs/production.tfvars). In CI, `terraform test` checks that it gets its own log group and 30-day retention. It was not applied to a real account |
| **Not tested** | The rollback that the pipeline starts when a version is healthy on the server but cannot be reached from outside |

The staging server does not run permanently, to save money.

## Kubernetes

**You need** Docker, [kind](https://kind.sigs.k8s.io), `kubectl` and `helm`.

```bash
scripts/k8s.sh up           # cluster, Traefik, metrics-server, version 1.0.0
scripts/k8s.sh rollout      # update to 2.0.0 and undo it, while sending requests
scripts/k8s.sh broken       # an image that cannot be pulled
scripts/k8s.sh monitoring   # kube-prometheus-stack and the Helm chart (optional)
scripts/k8s.sh down
```

The app answers on <http://hello.localhost:8088>. The script uses its own access file, so your `~/.kube/config` is not touched. To use `kubectl` yourself: `export KUBECONFIG="$PWD/.kubeconfig"`.

On any other cluster: create the secret as shown below, then run `kubectl apply -k k8s`. Without an Ingress controller: `kubectl -n hello-devops port-forward service/hello-devops 8080:80`.

### Update and rollback without downtime

`scripts/k8s.sh rollout` sends requests through the Ingress during both changes and counts the answers. Shortened output ([full log](docs/evidence/kubernetes.txt)):

```console
$ kubectl set image deployment/hello-devops app=ghcr.io/faiaz111/devops-task:2.0.0
$ kubectl rollout status deployment/hello-devops
Waiting for deployment "hello-devops" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "hello-devops" rollout to finish: 1 old replicas are pending termination...
deployment "hello-devops" successfully rolled out
Requests during the change, by status code:
    474 200
PASS: no failed requests

$ kubectl rollout undo deployment/hello-devops
deployment.apps/hello-devops rolled back
deployment "hello-devops" successfully rolled out
Requests during the change, by status code:
    451 200
PASS: no failed requests
```

Three settings make this work together:

- `maxUnavailable: 0`: an old pod stops only after a new one is ready.
- `preStop: sleep 5`: a stopping pod keeps answering until the load balancers have removed it.
- The app finishes its open requests after SIGTERM.

### Secrets

The ConfigMap holds normal settings. The only sensitive value is `METRICS_TOKEN`, which protects `/metrics`. It is created in the cluster and never written to a file:

```bash
kubectl create namespace hello-devops
kubectl -n hello-devops create secret generic hello-devops --from-literal=METRICS_TOKEN="$(openssl rand -hex 24)"
```

### Helm chart

[helm/hello-devops](helm/hello-devops) contains the same workload with values for each environment:

```bash
helm upgrade --install hello helm/hello-devops -n hello --values helm/hello-devops/values-production.yaml --set image.tag=1.0.1
```

`k8s/` is for reading and the local demo. With real environments I would keep only the chart.

### What would change for production on EKS

| Topic | Here | On EKS |
|---|---|---|
| Ingress | Traefik on a node port | AWS Load Balancer Controller creates an ALB, with a TLS certificate from ACM, and WAF if needed |
| Secrets | Created by hand | External Secrets Operator copies them from AWS Secrets Manager |
| AWS permissions | None needed | EKS Pod Identity or IRSA: each service account gets its own role, nodes get almost none |
| Nodes | One container | Karpenter adds nodes of the right size, in three availability zones |
| Deployment | `kubectl` | Argo CD applies what is in Git, and a canary release checks the error rate first |
| Images | GHCR, public | ECR in the same region, with an admission policy that allows only signed images |
| Network | Everything can talk | NetworkPolicies, and private nodes |
| Monitoring | In the cluster, 2 days | Amazon Managed Prometheus, or Thanos with S3 |

## Server health script

```bash
scripts/system_health.sh                                # readable report
scripts/system_health.sh --json --disk 80 --cpu 90 --mem 85
scripts/system_health.sh --help
```

Output in a container, with a low threshold to show a warning:

```console
$ scripts/system_health.sh --mem 15
===== 2026-12-13T10:33:13Z  056f97e5593a  status=warning =====
CPU:    14%
Memory: 16%
Load:   1.35 1.22 1.20 (1, 5 and 15 minutes, 8 CPUs)
Disk:
   31%  /s
    3%  /etc/hosts
Top 5 processes by memory (pid, user, mem%, command):
        8 root      0.0 bash
        ...
[WARNING] Memory usage is high: 16% (threshold 15%)
$ echo $?
1
```

| Exit code | Meaning |
|---|---|
| 0 | Healthy |
| 1 | Warning: a value reached its threshold |
| 2 | Critical: a value is at least halfway between its threshold and 100%. With `--disk 80`, that is 90% |
| 3 | The check itself failed, for example because of a wrong option |

The log rotates at 1 MB and five old files are kept (`--max-size-kb`, `--keep`). Set `HEALTH_WEBHOOK_URL` to send warnings to Slack or Discord.

**Run it every 5 minutes** with systemd, which the Terraform code also sets up on the server:

```bash
sudo install -m 755 scripts/system_health.sh /usr/local/bin/
sudo install -m 644 scripts/systemd/system-health.* /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
sudo tail -1 /var/log/system-health/health_log.txt
```

Or with cron: `*/5 * * * * root /usr/local/bin/system_health.sh --quiet --log-file /var/log/health_log.txt`

## Design decisions

**Alpine, not distroless.** I built both and scanned them on the same day:

| | Alpine | Distroless (Debian 13) |
|---|---|---|
| Python | 3.14.11 | 3.13.5, the version Debian ships |
| Vulnerabilities | 0, after removing pip | 34 HIGH, none with a fix available |
| Size on disk | 98 MB | 104 MB |
| Shell | Yes (BusyBox) | No |

Having no shell makes an attack harder, and I would choose distroless for a Go program. For Python, current security fixes matter more. The read-only filesystem, non-root user and dropped capabilities limit what the shell could be used for.

**EC2, not ECS or EKS.** The task asks for EC2, and for one small container it is the cheapest choice. The price is that updates, restarts and scaling are my job. For a real product I would start with ECS Fargate: rolling updates and several zones without servers to maintain. EKS is worth its cost when several teams run many services.

**GHCR, not ECR.** Reviewers can pull the image without an AWS account, and the server needs no registry permission. In a company that runs on AWS, I would use ECR with private images.

**SSM, not SSH.** No open port, no keys to store or rotate, and AWS logs each command. A custom SSM document goes one step further: the pipeline can run `deploy.sh` with a valid image of this repository, and nothing else.

**One Terraform configuration with two variable files, not workspaces.** Each environment has its own state file, and the differences are visible in [envs](terraform/envs). Modules would add a layer without a second user.

**State locking with S3, not DynamoDB.** Terraform can lock with a file in the same bucket since version 1.10, and the DynamoDB option is deprecated.

**The version comes from the run number.** Every release is unique without anyone editing a file or the pipeline writing to the repository. The downside is that the patch number says nothing about the change itself.

**Monitoring in a second Compose file.** `docker compose up` works without any setup for the app alone, and `.env` adds the rest.

**Traces go through Alloy and not directly to Tempo.** The app knows one address. Sampling, or another tracing system, would be a change in Alloy and not in the app.

## Deployment and rollback strategy

**How a release reaches production**

1. A pull request must pass all checks.
2. The merge builds one image. The same digest goes to staging and then to production, so production never gets something that was not tested.
3. `deploy.yml` verifies that the image was signed by the release workflow on `main`.
4. On the server, `deploy.sh` pulls the image first, then replaces the container and checks `/health`.
5. The pipeline checks `/health` and the version from outside.
6. To add a manual approval, set required reviewers on the GitHub environment `production`.

**How to roll back**

| Situation | What to do | Time |
|---|---|---|
| The new version does not become healthy | Nothing: `deploy.sh` starts the previous container again, and the pipeline fails visibly | Seconds after a crash, at most 60 s |
| Healthy on the server, but not from outside | Nothing: the pipeline deploys the previous image | Not measured |
| A bug is found later | `gh workflow run deploy.yml -f environment=production -f version=previous` | 23 s when measured |
| Go back further | The same with `-f version=1.0.12` | 39 s when measured |
| Kubernetes | `kubectl rollout undo deployment/hello-devops`, or `helm rollback hello` | Seconds |

Afterwards, revert the change in Git. Otherwise, the next release brings the bug back.

**Known limit:** with one server, a deployment interrupts the service for about two seconds (measured from outside), while the port moves from the old to the new container. Kubernetes, or two servers behind a load balancer, avoids that.

## Security considerations

| Area | Measures |
|---|---|
| Secrets | None in the repository. `.env` is ignored by Git. The metrics token of the server is created on the server and is not in the Terraform state. The Grafana password is required and has no default |
| Image | Non-root, read-only filesystem, no capabilities, no pip. Base image pinned by digest, Python packages by hash |
| Scanning | Trivy for the image and the Terraform code. The published images are scanned again for both architectures |
| Supply chain | Actions pinned to commits, signed images, SBOM, Dependabot. The server runs only digests that were signed by this pipeline |
| IAM | Server: write to its own log group, and talk to SSM. Pipeline: run one document on one instance. No access keys. The GitHub trust is limited to this repository *and* environment |
| Network | Port 80 in, 443 out. No SSH. `/metrics` needs a token on AWS and is not routed by the Ingress |
| Server | IMDSv2 with a hop limit of 1, so a container cannot get the credentials of the server. Encrypted disk |

**Known gaps:** there is no HTTPS on EC2, because that needs a domain. Do not send real data to it before adding a load balancer with a certificate. Outgoing traffic is limited by port and not by destination.

## Monthly AWS cost

On-demand prices for Singapore in December 2026, 730 hours, without free tier and tax.

| As built (one server) | USD |
|---|---|
| EC2 t4g.small | 15.50 |
| Public IPv4 address | 3.65 |
| Disk, 20 GB gp3 | about 1.90 |
| CloudWatch Logs, 5 GB | 3.65 |
| S3 state, data transfer below 100 GB | below 0.50 |
| **Total** | **about 25** |

Staging with a t4g.micro adds about 13 USD, or less if it is stopped outside working hours.

| For real production traffic | USD |
|---|---|
| Two servers in two zones, with disks and addresses | about 42 |
| Application Load Balancer with two addresses | about 28 |
| Logs, 10 GB | about 7 |
| **Total** | **about 77** |

EKS would add 73 USD for the control plane before the first node. A one-year savings plan lowers the server price by roughly a third.

## What I would improve with more time

1. HTTPS with a domain, a load balancer and ACM, and then two servers for updates without interruption.
2. `terraform plan` as a comment on pull requests, with a read-only role.
3. Service level objectives, with alerts on how fast the error budget is used instead of fixed thresholds.
4. Monitoring for the EC2 server as well. At the moment, it has logs and the health script, but no metrics or alerts.
5. A proxy in front of the Docker socket for Alloy.
6. A load test, to choose CPU and memory limits from measurements.

I left out the Ansible bonus on purpose: the server is created from user data and replaced when that changes, so nothing would be configured on it afterwards.

## Use of AI tools

I used Claude Code to speed up the solution development and to create the first drafts. I then reviewed and verified them and made necessary changes where needed. The results quoted on this page come from real runs, and the limits of the testing are listed [above](#what-was-tested-and-what-was-not).
