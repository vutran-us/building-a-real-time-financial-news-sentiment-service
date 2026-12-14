# Submission evidence

Results from running the project end to end on 2026-12-13/14. All screenshots are in [`starter/screenshots/`](starter/screenshots/).

| # | Rubric task | Evidence | Result |
|---|---|---|---|
| 1 | Data versioning (DVC) | [01-dvc-repro.png](starter/screenshots/01-dvc-repro.png) | Stages `prepare` → `clean`; 6,513 train / 1,629 test headlines, 444 cleaned stream posts; `dvc.lock` committed |
| 2 | Evaluation + MLflow tracking | [02-mlflow-run-params-metrics.png](starter/screenshots/02-mlflow-run-params-metrics.png), [02b-mlflow-metric-charts.png](starter/screenshots/02b-mlflow-metric-charts.png) | accuracy 0.6384, f1_weighted 0.5901, precision_weighted 0.6111, recall_weighted 0.6384 |
| 2 | Registry + promotion gate | [03-mlflow-registered-model-production.png](starter/screenshots/03-mlflow-registered-model-production.png) | f1_weighted 0.5901 ≥ threshold 0.56 → `finbert` v1 aliased `@production` |
| 3 | FastAPI service + tests | [04-pytest-passed.png](starter/screenshots/04-pytest-passed.png) | 10/10 integration tests pass (`/health`, `/predict`, `/predict/batch`, `/metrics`, 422 and 503 cases) |
| 3 | Load test (Locust) | [05-locust-stats.png](starter/screenshots/05-locust-stats.png) | 385 requests, 0 failures; predict : batch : health ≈ 3 : 1 : 1 |
| 4/6 | Docker Compose + Prometheus | [06-prometheus-targets-up.png](starter/screenshots/06-prometheus-targets-up.png), [06c-prometheus-query.png](starter/screenshots/06c-prometheus-query.png) | Job `finbert-api` scraping `api:8000/metrics` is UP; `prediction_requests_total` increments |
| 5 | Deepchecks drift gate | [06b-deepchecks-pass.png](starter/screenshots/06b-deepchecks-pass.png) | Property drift (Sentiment) 0.4042 < 0.5; prediction drift 0.2317 < 0.6 → PASS |
| 5 | CI/CD pipeline | [08-github-actions-green.png](starter/screenshots/08-github-actions-green.png) | `lint` → `test` + `deepchecks` → `Build and Push to ECR` → `deploy`, all green |
| 5 | ECS Fargate deployment | [09-ecs-service-running.png](starter/screenshots/09-ecs-service-running.png), [10-endpoint-predict.png](starter/screenshots/10-endpoint-predict.png) | `finbert-api-service` 1/1 running and healthy; public `/health` ok and `/predict` returns sentiment |
| 6 | Production monitoring (MLflow) | [07-mlflow-monitoring-stream.png](starter/screenshots/07-mlflow-monitoring-stream.png) | `pct_positive`, `pct_negative`, `pct_neutral`, `avg_confidence` and `avg_latency_ms` logged per window |

## Where each deliverable is

The project lives in `starter/`, the layout Udacity provided. The workflow is at the repo root so GitHub Actions can run it.

| Task | Deliverable files |
|---|---|
| 1 DVC | [starter/dvc.yaml](starter/dvc.yaml), [starter/dvc.lock](starter/dvc.lock), [starter/params.yaml](starter/params.yaml) |
| 2 MLflow | [starter/scripts/evaluate.py](starter/scripts/evaluate.py), [starter/scripts/promote.py](starter/scripts/promote.py) |
| 3 API + tests | [starter/app/main.py](starter/app/main.py), [starter/tests/test_api.py](starter/tests/test_api.py), [starter/scripts/locustfile.py](starter/scripts/locustfile.py) |
| 4 Containers | [starter/Dockerfile](starter/Dockerfile), [starter/docker-compose.yml](starter/docker-compose.yml), [starter/requirements-prod.txt](starter/requirements-prod.txt) |
| 5 CI/CD | [.github/workflows/ci-cd.yml](.github/workflows/ci-cd.yml), [starter/scripts/run_deepchecks.py](starter/scripts/run_deepchecks.py), AWS scripts in [starter/aws/](starter/aws/) |
| 6 Monitoring | [starter/app/main.py](starter/app/main.py) (metrics and JSON logs), [starter/prometheus.yml](starter/prometheus.yml), [starter/monitoring/stream.py](starter/monitoring/stream.py) |

Stand-out item implemented: `requirements-prod.txt` installs a CPU-only PyTorch wheel with `--no-cache-dir` to keep the image small.

## Notes

- **Model quality:** f1_weighted 0.59 clears the gate, but neutral recall is only 0.14, so the model rarely predicts "neutral". A retrain or threshold tuning would be the next improvement.
- **Security:** AWS credentials were held only in GitHub Actions secrets and removed after the run. The container runs as non-root (UID 10001) with all Linux capabilities dropped, and the image uses CPU-only torch. Actions are pinned by commit SHA, and the workflow token is read-only.
- **Cost control:** AWS resources were torn down after the evidence was captured (`starter/aws/teardown.sh`). To redeploy, run `starter/aws/setup.sh`, set the secrets, and push to `main`.
- **Deploy fix during the run:** the first deploy was rolled back by the ECS circuit breaker, because a read-only root filesystem left torch with no writable temp directory. Removing that setting from the task definition fixed it (see `starter/aws/task-definition.template.json`).
