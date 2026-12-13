"""
Production monitoring stream for FinBERT sentiment API.

Reads headlines from data/stream.csv, sends them to the /predict endpoint,
and logs aggregated metrics to MLflow every WINDOW_SIZE predictions.

Each observation window logs:
    - Sentiment distribution (% positive, % negative, % neutral)
    - Average confidence score
    - Average latency (ms)

Run from the project root:
    python monitoring/stream.py
"""

import os
import sys
import time

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import mlflow
import pandas as pd
import requests
from dotenv import load_dotenv

load_dotenv()

API_URL = f"http://{os.getenv('API_HOST', 'localhost')}:{os.getenv('API_PORT', 8000)}"
MLFLOW_TRACKING_URI = os.getenv("MLFLOW_TRACKING_URI", "http://localhost:5000")
MLFLOW_EXPERIMENT_NAME = os.getenv("MLFLOW_EXPERIMENT_NAME", "finbert-evaluation")
WINDOW_SIZE = 50  # number of predictions per observation window
SLEEP_MS = 100    # delay between requests to simulate real traffic (ms)


def predict(text: str) -> dict:
    response = requests.post(
        f"{API_URL}/predict",
        json={"text": text},
        timeout=10,
    )
    response.raise_for_status()
    return response.json()

MLFLOW_MONITORING_EXPERIMENT = os.getenv(
    "MLFLOW_MONITORING_EXPERIMENT", f"{MLFLOW_EXPERIMENT_NAME}-monitoring"
)
SENTIMENTS = ("positive", "negative", "neutral")


def log_window(window: list[dict], window_idx: int) -> None:
    """Log aggregated metrics for one observation window to MLflow."""
    n = len(window)
    if n == 0:
        return
    counts = {s: sum(1 for r in window if r["sentiment"] == s) for s in SENTIMENTS}
    metrics = {
        "pct_positive": counts["positive"] / n * 100,
        "pct_negative": counts["negative"] / n * 100,
        "pct_neutral": counts["neutral"] / n * 100,
        "avg_confidence": sum(r["confidence"] for r in window) / n,
        "avg_latency_ms": sum(r["latency_ms"] for r in window) / n,
    }
    mlflow.log_metrics(metrics, step=window_idx)
    print(
        f"[window {window_idx}] n={n} "
        + " ".join(f"{k}={v:.2f}" for k, v in metrics.items())
    )


def main():
    df = pd.read_csv(os.path.join("data", "stream.csv"))
    headlines = df["text"].dropna().astype(str).tolist()
    print(f"Loaded {len(headlines)} headlines from data/stream.csv; API={API_URL}")

    mlflow.set_tracking_uri(MLFLOW_TRACKING_URI)
    mlflow.set_experiment(MLFLOW_MONITORING_EXPERIMENT)

    window: list[dict] = []
    window_idx = 0
    errors = 0

    with mlflow.start_run(run_name="production-stream"):
        mlflow.set_tag("run_type", "monitoring")
        mlflow.log_params(
            {
                "api_url": API_URL,
                "window_size": WINDOW_SIZE,
                "sleep_ms": SLEEP_MS,
                "n_headlines": len(headlines),
            }
        )

        for text in headlines:
            try:
                window.append(predict(text))
            except requests.RequestException as e:
                errors += 1
                print(f"Request failed: {e}")
            if len(window) == WINDOW_SIZE:
                log_window(window, window_idx)
                window, window_idx = [], window_idx + 1
            time.sleep(SLEEP_MS / 1000)

        # Log the final partial window so no predictions are dropped.
        if window:
            log_window(window, window_idx)
            window_idx += 1
        mlflow.log_metric("request_errors", errors)

    print(f"Done: {window_idx} windows logged, {errors} request errors.")

if __name__ == "__main__":
    main()
