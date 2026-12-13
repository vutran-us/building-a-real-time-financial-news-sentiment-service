# FinBERT sentiment service: runbook

Order of operations, the checks that prove each task works, AWS setup and
teardown. Commands run from `starter/` unless stated.

## 0. Setup (Udacity workspace)

```bash
cp .env.example .env          # defaults already filled; MODEL_STAGE=production is the alias
# For local (non-Docker) runs set MLFLOW_TRACKING_URI="http://localhost:5000" in .env
python scripts/smoke_test.py  # downloads + patches the model config
mlflow server --port 5000 --host 0.0.0.0 --allowed-hosts "*" &
```

## 1. DVC (rubric: dvc.yaml + dvc.lock committed)

```bash
dvc init --subdir             # skip if starter/.dvc/ already exists (it does in this package)
dvc repro                     # creates data/train.csv, data/test.csv, data/stream.csv + dvc.lock
dvc dag                       # expect prepare and clean (independent stages)
git add dvc.yaml dvc.lock data/.gitignore .dvc .dvcignore
```

`dvc.lock` must come from YOUR run against the real HuggingFace dataset; do not
copy one from elsewhere.

## 2. MLflow

```bash
python scripts/evaluate.py    # logs params + accuracy/f1_weighted/precision_weighted/recall_weighted, registers "finbert"
python scripts/promote.py     # sets alias "production" if f1_weighted >= promote.f1_threshold (0.56)
```

Check: MLflow UI > Models > finbert shows version N with alias `production`.
If F1 is below 0.56 the script prints "Model NOT promoted ..." and the alias is unchanged.

## 3. API, tests, load test

```bash
# MLflow-backed (needs step 2 and MLFLOW_TRACKING_URI=http://localhost:5000):
python app/main.py
# Tests use the HuggingFace model, like CI:
MODEL_SOURCE=huggingface pytest tests/ -v
locust -f scripts/locustfile.py --host http://localhost:8000      # UI on :8089
```

## 4. Docker (NOT in the Udacity workspace)

On your own machine, with MLflow running on the host:

```bash
docker compose up --build -d
docker compose ps             # api should become "healthy" (start period 90 s)
curl -s localhost:8000/health
open http://localhost:9090    # Prometheus: query prediction_requests_total
```

`requirements-prod.txt` installs CPU-only torch. To document the size difference
(stand-out), build once with the default CUDA torch and once with this file, and
compare `docker image ls`. Measured here on a test build: the default PyPI
(CUDA) torch image was 9.46 GB before adding the model. The CPU-only size is
printed by the CI build job ("Image size: ...").

## 5. AWS + CI/CD

Prerequisites: AWS CLI v2, credentials from the Udacity Cloud Resources tab
exported in the shell (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
`AWS_SESSION_TOKEN`), and `gh` logged in to your repo.

```bash
AWS_REGION=us-east-1 bash aws/setup.sh   # ECR, finbert-sg, log group, role, cluster, task def, service (0 tasks)
gh secret set AWS_ACCESS_KEY_ID          # prompts; avoids shell history
gh secret set AWS_SECRET_ACCESS_KEY
gh secret set AWS_SESSION_TOKEN
gh secret set AWS_REGION   --body us-east-1
gh secret set ECR_REGISTRY --body "<account-id>.dkr.ecr.us-east-1.amazonaws.com"   # setup.sh prints this
git push origin main                     # lint -> test + deepchecks -> build -> deploy
bash aws/endpoint.sh                     # prints http://<public-ip>, probes /health and /predict
```

Cloud Lab keys expire with the lab session. Before each push, re-run the three
`gh secret set AWS_*` commands with fresh keys or build/deploy fail with
`ExpiredToken`.

### Sizing and cost (us-east-1, Fargate list price)

| Task size | Approx. $/hour incl. public IPv4 | Approx. per day | Notes |
|---|---|---|---|
| 0.5 vCPU / 1 GB | 0.030 | 0.71 | Not used: FinBERT (~440 MB fp32) + torch + Python is likely to exceed 1 GB (OOM risk) |
| **0.5 vCPU / 2 GB** (chosen) | **0.034** | **0.82** | Enough memory; slower inference. `OMP_NUM_THREADS=1` avoids thread oversubscription |
| 1 vCPU / 2 GB | 0.054 | 1.30 | Use if latency matters for the demo |

Pause without deleting anything: `bash aws/scale.sh 0` (resume: `bash aws/scale.sh 1`).

### Security choices

- Container runs as UID 10001 with a read-only root filesystem, all Linux capabilities
  dropped, and a writable `/tmp` volume only. Port 80 is bound without root via the
  `net.ipv4.ip_unprivileged_port_start=80` sysctl.
- The model is baked into the image at build time, so tasks need no access to HuggingFace.
  The public IP is only there to pull from ECR, since there is no NAT or VPC endpoint.
- `finbert-sg` allows 0.0.0.0/0 on port 80 because the rubric requires it. `/metrics` is
  therefore public too. For anything beyond the demo, restrict the source to your /32.
- GitHub Actions are pinned to commit SHAs, and the workflow token is `contents: read`.
- ECR scans on push and keeps the last 5 images. Logs are kept for 1 day.

## 6. Monitoring

```bash
API_HOST=localhost python monitoring/stream.py
```

MLflow > experiment `finbert-evaluation-monitoring` > run `production-stream`
has charts of pct_positive/pct_negative/pct_neutral, avg_confidence and
avg_latency_ms by window step.

## Teardown checklist (do this whenever you step away for hours)

```bash
bash aws/teardown.sh          # type "delete": service, task defs, cluster, ECR (all images), SG, log group
# DELETE_EXEC_ROLE=1 bash aws/teardown.sh --yes   # also the IAM role, only if setup.sh created it
gh secret delete AWS_ACCESS_KEY_ID; gh secret delete AWS_SECRET_ACCESS_KEY; gh secret delete AWS_SESSION_TOKEN
```

The script ends with a verification block where every line should be empty or
`INACTIVE`. Check Cost Explorer the next day, since cost data lags by up to 24 h.
