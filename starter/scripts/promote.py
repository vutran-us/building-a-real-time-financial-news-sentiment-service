"""
Promote the latest version of the registered model to Production
if the weighted F1 score from the most recent evaluation run exceeds
the required threshold.

Run:
    python scripts/promote.py
"""

import os
import sys

import yaml
from dotenv import load_dotenv
from mlflow.tracking import MlflowClient

load_dotenv()

PRODUCTION_ALIAS = "production"


def load_params() -> dict:
    with open("params.yaml") as f:
        return yaml.safe_load(f)["promote"]


def get_latest_f1(client: MlflowClient, experiment_name: str) -> tuple[str, float]:
    """
    Return the run_id and f1_weighted of the most recent evaluation run.
    """
    experiment = client.get_experiment_by_name(experiment_name)
    if experiment is None:
        raise ValueError(
            f"MLflow experiment '{experiment_name}' not found. "
            "Run scripts/evaluate.py first."
        )

    runs = client.search_runs(
        experiment_ids=[experiment.experiment_id],
        # Only evaluation runs carry f1_weighted; the tag keeps monitoring runs out.
        filter_string="tags.run_type = 'evaluation' and attributes.status = 'FINISHED'",
        order_by=["attributes.start_time DESC"],
        max_results=1,
    )
    if not runs:
        raise ValueError(f"No finished evaluation run found in '{experiment_name}'.")

    run = runs[0]
    f1 = run.data.metrics.get("f1_weighted")
    if f1 is None:
        raise ValueError(f"Run {run.info.run_id} has no f1_weighted metric.")
    return run.info.run_id, float(f1)


def promote(client: MlflowClient, model_name: str):
    versions = client.search_model_versions(f"name = '{model_name}'")
    if not versions:
        raise ValueError(f"No registered versions found for model '{model_name}'.")

    # get the latest version of the model
    latest = max(versions, key=lambda v: int(v.version))
    client.set_registered_model_alias(model_name, PRODUCTION_ALIAS, latest.version)
    print(
        f"Promoted '{model_name}' version {latest.version} "
        f"(run {latest.run_id}) to alias '{PRODUCTION_ALIAS}'."
    )
    return latest


def main():
    tracking_uri = os.getenv("MLFLOW_TRACKING_URI", "http://localhost:5000")
    experiment_name = os.getenv("MLFLOW_EXPERIMENT_NAME", "finbert-evaluation")
    model_name = os.getenv("MODEL_NAME", "finbert")

    threshold = float(load_params()["f1_threshold"])
    client = MlflowClient(tracking_uri=tracking_uri)

    run_id, f1 = get_latest_f1(client, experiment_name)
    print(f"Latest evaluation run {run_id}: f1_weighted={f1:.4f} (threshold {threshold})")

    if f1 >= threshold:
        promote(client, model_name)
    else:
        print(
            f"Model NOT promoted: f1_weighted {f1:.4f} is below the "
            f"threshold {threshold}. The '{PRODUCTION_ALIAS}' alias is unchanged."
        )
        sys.exit(0)


if __name__ == "__main__":
    main()
