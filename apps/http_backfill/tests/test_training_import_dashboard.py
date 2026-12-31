"""Dashboard bars auto-fill for imported stocks; no network, no real workspace."""
from pathlib import Path
import sys

APP = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(APP))
import training_import


def _write_bars(path, codes):
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = ["instrument_code,trade_date,close"]
    lines += [f"{code},2026-01-05,10.0" for code in codes]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def _workspace(tmp_path):
    _write_bars(tmp_path / "pipeline-runs/market-data-v0-training-db-20261002/daily-bars-qfq.csv", ["600000"])
    _write_bars(tmp_path / "pipeline-runs/market-data-v0-20260916/daily-bars-qfq.csv", [])
    _write_bars(tmp_path / training_import.EXTRA_BARS_CSV, ["002415"])
    script = tmp_path / training_import.FETCH_EXTRA_BARS
    script.parent.mkdir(parents=True, exist_ok=True)
    script.write_text("# stub\n", encoding="utf-8")
    return tmp_path


class Result:
    returncode = 0
    stdout = "ok"
    stderr = ""


def test_codes_already_in_bars_do_not_call_fetcher(tmp_path):
    ws = _workspace(tmp_path)

    def runner(*args, **kwargs):
        raise AssertionError("fetch must not run when bars already exist")

    out = training_import.ensure_dashboard_bars(["600000", "002415"], workspace=ws, runner=runner)
    assert out["status"] == "already_present"
    assert out["needed"] == []


def test_new_stock_fetch_keeps_existing_extra_codes(tmp_path):
    ws = _workspace(tmp_path)
    calls = []

    def runner(argv, **kwargs):
        calls.append(argv)
        # fetch_extra_bars.py rewrites the extra CSV with exactly the codes passed
        _write_bars(ws / training_import.EXTRA_BARS_CSV, argv[2:])
        return Result()

    out = training_import.ensure_dashboard_bars(["688999"], workspace=ws, runner=runner)
    assert out["status"] == "ok"
    assert out["needed"] == ["688999"] and out["fetched"] == ["688999"]
    assert calls[0][2:] == ["002415", "688999"]  # prior extra code kept in the call
    assert "688999" in training_import._csv_codes(ws / training_import.EXTRA_BARS_CSV)


def test_extra_code_already_in_main_is_not_refetched(tmp_path):
    ws = _workspace(tmp_path)
    # main CSV has since been extended to include 002415; its extra rows are redundant
    _write_bars(ws / "pipeline-runs/market-data-v0-training-db-20261002/daily-bars-qfq.csv",
                ["600000", "002415"])
    calls = []

    def runner(argv, **kwargs):
        calls.append(argv)
        _write_bars(ws / training_import.EXTRA_BARS_CSV, argv[2:])
        return Result()

    out = training_import.ensure_dashboard_bars(["688999"], workspace=ws, runner=runner)
    assert out["status"] == "ok"
    assert calls[0][2:] == ["688999"]  # 002415 not re-fetched: it is in main now


def test_missing_fetcher_script_is_reported_not_raised(tmp_path):
    ws = _workspace(tmp_path)
    (ws / training_import.FETCH_EXTRA_BARS).unlink()
    out = training_import.ensure_dashboard_bars(["688999"], workspace=ws)
    assert out["status"] == "script_missing" and out["needed"] == ["688999"]


def test_partial_fetch_reports_what_is_still_missing(tmp_path):
    ws = _workspace(tmp_path)

    def runner(argv, **kwargs):
        return Result()

    out = training_import.ensure_dashboard_bars(["688999"], workspace=ws, runner=runner)
    assert out["status"] == "partial" and out["fetched"] == [] and out["needed"] == ["688999"]


def test_workspace_root_points_at_myresearcher():
    root = training_import._workspace_root()
    assert root.name == "MyResearcher"
    assert (root / "worktrees" / "dashboard-k3-experiments").is_dir()
