"""
Model quality check (drift) using deepchecks

Run:
    python scripts/run_deepchecks.py
"""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

import pandas as pd
import yaml
from deepchecks.nlp import TextData
from deepchecks.nlp.checks import PredictionDrift, PropertyDrift
from dotenv import load_dotenv

from app.utils import load_classifier

load_dotenv()


def load_params() -> dict:
    with open("params.yaml") as f:
        return yaml.safe_load(f)["deepchecks"]


# deepchecks downloads a fastText language-ID model on first use; keep it in a
# fixed folder so CI can cache it between runs.
MODELS_DIR = os.getenv("DEEPCHECKS_MODELS_DIR", ".nlp-models")
REPORTS_DIR = os.getenv("DEEPCHECKS_REPORTS_DIR", "reports")
SENTIMENT_PROPERTY = "Sentiment"


def run_predictions(classifier, texts: list[str]) -> list[str]:
    results = classifier(texts, batch_size=32, truncation=True, max_length=512)
    return [r["label"] for r in results]


def save_report(result, filename: str) -> None:
    """Save an HTML report for CI artifacts. Reporting never decides the gate."""
    path = os.path.join(REPORTS_DIR, filename)
    try:
        # as_widget=False avoids the ipywidgets/anywidget dependency.
        result.save_as_html(path, as_widget=False)
        print(f"Report saved: {path}")
    except Exception as e:  # report generation is best-effort
        print(f"[WARN] Could not save report {path}: {e}")


def main():
    params = load_params()
    property_drift_threshold = params["property_drift_threshold"]
    prediction_drift_threshold = params["prediction_drift_threshold"]

    print("Loading production model...")

    classifier = load_classifier()

    stream_df = pd.read_csv("data/stream.csv")
    test_df = pd.read_csv("data/test.csv")

    stream_texts = stream_df["text"].tolist()
    test_texts = test_df["text"].tolist()

    # Reference = held-out test set; current = cleaned production stream.
    test_dataset = TextData(raw_text=test_texts, task_type="text_classification")
    stream_dataset = TextData(raw_text=stream_texts, task_type="text_classification")
    for dataset in (test_dataset, stream_dataset):
        dataset.calculate_builtin_properties(
            include_properties=[SENTIMENT_PROPERTY], models_storage=MODELS_DIR
        )

    os.makedirs(REPORTS_DIR, exist_ok=True)
    failures = []

    # 1. NLP property drift on the "Sentiment" property.
    property_result = PropertyDrift().run(
        train_dataset=test_dataset, test_dataset=stream_dataset
    )
    save_report(property_result, "property_drift.html")
    property_drift = float(property_result.value[SENTIMENT_PROPERTY]["Drift score"])
    print(
        f"Property drift ({SENTIMENT_PROPERTY}): {property_drift:.4f} "
        f"(threshold {property_drift_threshold})"
    )
    if property_drift > property_drift_threshold:
        failures.append(
            f"Property drift on '{SENTIMENT_PROPERTY}' {property_drift:.4f} "
            f"exceeds threshold {property_drift_threshold}"
        )

    # 2. Prediction drift between model outputs on the two datasets.
    print("Running predictions on test and stream datasets...")
    test_predictions = run_predictions(classifier, test_texts)
    stream_predictions = run_predictions(classifier, stream_texts)
    prediction_result = PredictionDrift().run(
        train_dataset=test_dataset,
        test_dataset=stream_dataset,
        train_predictions=test_predictions,
        test_predictions=stream_predictions,
    )
    save_report(prediction_result, "prediction_drift.html")
    prediction_drift = float(prediction_result.value["Drift score"])
    print(
        f"Prediction drift: {prediction_drift:.4f} "
        f"(threshold {prediction_drift_threshold})"
    )
    if prediction_drift > prediction_drift_threshold:
        failures.append(
            f"Prediction drift {prediction_drift:.4f} exceeds threshold "
            f"{prediction_drift_threshold}"
        )

    if failures:
        for failure in failures:
            print(f"[FAIL] {failure}")
        sys.exit(1)
    print("[PASS] Drift checks within thresholds.")

if __name__ == "__main__":
    main()
