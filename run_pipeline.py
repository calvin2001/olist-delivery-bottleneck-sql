#!/usr/bin/env python3
"""
Olist Delivery Bottleneck Analysis — end-to-end pipeline.

What it does
------------
1. Checks that the 9 official Kaggle CSVs exist in --data-dir (default: data/raw).
2. Runs sql/00_load_and_dq.sql ... sql/06_promise_buffer_simulation.sql in order
   against a DuckDB database (default: data/olist.duckdb).
3. Every SELECT annotated with an `-- @export: <name>.csv` marker is written to
   outputs/tables/<name>.csv.
4. Renders 3 portfolio charts to outputs/figures/*.png from those exported CSVs.

Usage
-----
    python run_pipeline.py
    python run_pipeline.py --data-dir /path/to/olist/csvs
    python run_pipeline.py --db-path data/olist.duckdb

Dataset: https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce
"""

from __future__ import annotations

import argparse
import csv
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SQL_DIR = ROOT / "sql"
TABLES_DIR = ROOT / "outputs" / "tables"
FIGURES_DIR = ROOT / "outputs" / "figures"
DEFAULT_DB = ROOT / "data" / "olist.duckdb"
KAGGLE_URL = "https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce"

REQUIRED_CSVS = [
    "olist_orders_dataset.csv",
    "olist_order_items_dataset.csv",
    "olist_order_payments_dataset.csv",
    "olist_order_reviews_dataset.csv",
    "olist_customers_dataset.csv",
    "olist_sellers_dataset.csv",
    "olist_products_dataset.csv",
    "product_category_name_translation.csv",
    "olist_geolocation_dataset.csv",
]

EXPORT_RE = re.compile(r"--\s*@export:\s*([A-Za-z0-9_.\-]+\.csv)")

# Resume-matched palette: deep navy / slate with restrained accents.
NAVY = "#13294B"
SLATE = "#4F6D8F"
STEEL = "#9DB4CE"
GOLD = "#C9A227"
CORAL = "#C8553D"
INK = "#1B1F24"
GRID = "#DCE3EC"
BG = "#F7F9FC"


# ---------------------------------------------------------------------------
# SQL helpers
# ---------------------------------------------------------------------------
def split_statements(sql_text: str) -> list[tuple[str | None, str]]:
    """Split a SQL script into statements, honouring quotes and comments.

    Returns a list of (export_filename_or_None, statement_sql). Comments stay
    attached to the statement that follows them so that an `-- @export:` marker
    placed above a SELECT is detected for that statement.
    """
    statements: list[str] = []
    buf: list[str] = []
    i, n = 0, len(sql_text)
    in_single = in_double = in_line = in_block = False

    while i < n:
        ch = sql_text[i]
        nxt = sql_text[i + 1] if i + 1 < n else ""
        if in_line:
            buf.append(ch)
            if ch == "\n":
                in_line = False
            i += 1
            continue
        if in_block:
            buf.append(ch)
            if ch == "*" and nxt == "/":
                buf.append("/")
                i += 2
                in_block = False
                continue
            i += 1
            continue
        if in_single:
            buf.append(ch)
            if ch == "'":
                if nxt == "'":
                    buf.append("'")
                    i += 2
                    continue
                in_single = False
            i += 1
            continue
        if in_double:
            buf.append(ch)
            if ch == '"':
                if nxt == '"':
                    buf.append('"')
                    i += 2
                    continue
                in_double = False
            i += 1
            continue
        if ch == "-" and nxt == "-":
            buf.append("--")
            i += 2
            in_line = True
            continue
        if ch == "/" and nxt == "*":
            buf.append("/*")
            i += 2
            in_block = True
            continue
        if ch == "'":
            buf.append(ch)
            in_single = True
            i += 1
            continue
        if ch == '"':
            buf.append(ch)
            in_double = True
            i += 1
            continue
        if ch == ";":
            stmt = "".join(buf).strip()
            if stmt:
                statements.append(stmt)
            buf = []
            i += 1
            continue
        buf.append(ch)
        i += 1

    tail = "".join(buf).strip()
    if tail:
        statements.append(tail)

    result: list[tuple[str | None, str]] = []
    for stmt in statements:
        match = EXPORT_RE.search(stmt)
        cleaned = EXPORT_RE.sub("", stmt).strip()
        if _strip_comments(cleaned).strip():
            result.append((match.group(1) if match else None, cleaned))
    return result


def _strip_comments(sql: str) -> str:
    """Remove -- line comments and /* */ block comments (quote-aware)."""
    out: list[str] = []
    i, n = 0, len(sql)
    in_single = in_double = False
    while i < n:
        ch = sql[i]
        nxt = sql[i + 1] if i + 1 < n else ""
        if not in_single and not in_double:
            if ch == "-" and nxt == "-":
                while i < n and sql[i] != "\n":
                    i += 1
                continue
            if ch == "/" and nxt == "*":
                i += 2
                while i + 1 < n and not (sql[i] == "*" and sql[i + 1] == "/"):
                    i += 1
                i += 2
                continue
        if ch == "'" and not in_double:
            if in_single and nxt == "'":
                out.append("''")
                i += 2
                continue
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        out.append(ch)
        i += 1
    return "".join(out)


def _csv_cell(value):
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    return value


def write_csv(path: Path, columns: list[str], rows: list[tuple]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(columns)
        for row in rows:
            writer.writerow([_csv_cell(v) for v in row])


# ---------------------------------------------------------------------------
# Pipeline steps
# ---------------------------------------------------------------------------
def check_inputs(data_dir: Path) -> list[str]:
    missing = [name for name in REQUIRED_CSVS if not (data_dir / name).is_file()]
    return missing


def run_sql(con, con_mod, data_dir: Path) -> list[str]:
    sql_files = sorted(SQL_DIR.glob("[0-9][0-9]_*.sql"))
    if not sql_files:
        raise RuntimeError(f"No SQL files found in {SQL_DIR}")

    data_dir_posix = str(data_dir.resolve()).replace("\\", "/")
    # data_dir may contain a single quote in pathological paths; escape it.
    con.execute("SET VARIABLE data_dir = ?", [data_dir_posix])

    exported: list[str] = []
    for sql_file in sql_files:
        text = sql_file.read_text(encoding="utf-8")
        statements = split_statements(text)
        print(f"[sql] {sql_file.name} ({len(statements)} statement(s))")
        for export_name, stmt in statements:
            if export_name:
                rel = con.execute(stmt)
                columns = [d[0] for d in rel.description]
                rows = rel.fetchall()
                write_csv(TABLES_DIR / export_name, columns, rows)
                exported.append(export_name)
                print(f"       export -> outputs/tables/{export_name} ({len(rows)} rows)")
            else:
                con.execute(stmt)
    return exported


# ---------------------------------------------------------------------------
# Charts
# ---------------------------------------------------------------------------
def _matplotlib():
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    plt.rcParams.update(
        {
            "figure.facecolor": BG,
            "axes.facecolor": BG,
            "savefig.facecolor": BG,
            "axes.edgecolor": GRID,
            "axes.labelcolor": INK,
            "axes.titlecolor": NAVY,
            "text.color": INK,
            "xtick.color": SLATE,
            "ytick.color": SLATE,
            "axes.grid": True,
            "grid.color": GRID,
            "grid.linewidth": 0.8,
            "axes.spines.top": False,
            "axes.spines.right": False,
            "font.family": "DejaVu Sans",
            "axes.titlesize": 14,
            "axes.titleweight": "bold",
            "axes.labelsize": 10.5,
            "xtick.labelsize": 9.5,
            "ytick.labelsize": 9.5,
            "legend.frameon": False,
            "legend.fontsize": 9.5,
        }
    )
    return plt


def _read_table(name: str):
    import pandas as pd

    path = TABLES_DIR / name
    if not path.is_file():
        print(f"[plot] skip — missing table {name}")
        return None
    return pd.read_csv(path)


def plot_stage_lead_time(plt) -> str | None:
    df = _read_table("01_stage_lead_time_by_outcome.csv")
    if df is None:
        return None
    stages = ["approval_lag", "seller_handling", "carrier_transit"]
    labels = ["Approval lag", "Seller handling", "Carrier transit"]
    df = df[df["stage"].isin(stages)]
    if df.empty:
        print("[plot] skip 01_stage_lead_time.png — no stage rows")
        return None

    outcomes = [o for o in ["on_time", "late"] if o in set(df["promise_outcome"])]
    colors = {"on_time": SLATE, "late": CORAL}
    title_names = {"on_time": "On-time", "late": "Late"}

    fig, ax = plt.subplots(figsize=(9.5, 5.4))
    n_out = len(outcomes)
    width = 0.8 / max(n_out, 1)
    x = list(range(len(stages)))
    for idx, outcome in enumerate(outcomes):
        sub = df[df["promise_outcome"] == outcome].set_index("stage")
        vals = [float(sub.loc[s, "mean_days"]) if s in sub.index else 0.0 for s in stages]
        pos = [xi + (idx - (n_out - 1) / 2) * width for xi in x]
        bars = ax.bar(
            pos,
            vals,
            width=width * 0.92,
            color=colors.get(outcome, STEEL),
            label=title_names.get(outcome, outcome),
            edgecolor="white",
            linewidth=0.8,
            zorder=3,
        )
        for bar, v in zip(bars, vals):
            ax.annotate(
                f"{v:.1f}",
                (bar.get_x() + bar.get_width() / 2, bar.get_height()),
                textcoords="offset points",
                xytext=(0, 4),
                ha="center",
                va="bottom",
                fontsize=9,
                color=NAVY,
            )

    ax.set_xticks(x)
    ax.set_xticklabels(labels)
    ax.set_ylabel("Mean duration (days)")
    ax.set_title("Where delivery time goes: on-time vs. late orders")
    ax.set_axisbelow(True)
    ax.grid(axis="x", visible=False)
    ax.legend(loc="upper left")
    fig.text(
        0.01,
        0.01,
        "Stage means from outputs/tables/01_stage_lead_time_by_outcome.csv (delivered orders).",
        fontsize=8,
        color=SLATE,
    )
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    out = FIGURES_DIR / "01_stage_lead_time.png"
    fig.savefig(out, dpi=200)
    plt.close(fig)
    return str(out)


def plot_delay_vs_review(plt) -> str | None:
    df = _read_table("03_delay_bucket_impact.csv")
    if df is None or df.empty:
        return None
    order = ["early_4p", "early_1_3", "on_time", "late_1_2", "late_3_7", "late_8p"]
    # "on_time" bucket = delivered exactly on the promised calendar date (0 days
    # early/late); label it as the due date rather than "On time" so it is not
    # confused with the early buckets.
    labels = ["≤ -4d", "-3 to -1d", "0d (due date)", "1-2d late", "3-7d late", "≥ 8d late"]
    df = df.set_index("delay_bucket").reindex(order).reset_index()
    df["label"] = labels
    colors = [SLATE, SLATE, NAVY, GOLD, CORAL, "#8E2A1B"]

    fig, ax = plt.subplots(figsize=(9.5, 5.4))
    x = list(range(len(df)))
    bars = ax.bar(
        x,
        df["avg_review_score"].astype(float),
        color=colors,
        width=0.68,
        edgecolor="white",
        linewidth=0.8,
        zorder=3,
        label="Avg review score (left)",
    )
    ax.set_ylim(0, 5.0)
    ax.set_ylabel("Average review score (1-5)")
    ax.set_xticks(x)
    ax.set_xticklabels(df["label"])
    ax.set_axisbelow(True)
    ax.grid(axis="x", visible=False)

    for bar, score, pct1, n in zip(
        bars,
        df["avg_review_score"].astype(float),
        df["pct_1_star"].astype(float),
        df["n_orders"].astype(int),
    ):
        ax.annotate(
            f"{score:.2f}",
            (bar.get_x() + bar.get_width() / 2, bar.get_height()),
            textcoords="offset points",
            xytext=(0, 5),
            ha="center",
            va="bottom",
            fontsize=9.5,
            color=NAVY,
        )
        ax.annotate(
            f"1★ {pct1:.1f}%",
            (bar.get_x() + bar.get_width() / 2, 0.12),
            ha="center",
            va="bottom",
            fontsize=8.5,
            color="white",
        )

    ax2 = ax.twinx()
    # White outline (path effect + marker edge) keeps the navy line and markers
    # visible where they cross the dark navy "0d" bar.
    import matplotlib.patheffects as pe

    ax2.plot(
        x,
        df["pct_1_star"].astype(float),
        color=NAVY,
        marker="o",
        linewidth=1.8,
        markersize=5.5,
        markeredgecolor="white",
        markeredgewidth=1.3,
        zorder=5,
        label="% 1-star (right)",
        path_effects=[pe.Stroke(linewidth=3.6, foreground="white"), pe.Normal()],
    )
    ax2.set_ylabel("% of reviewed orders rated 1 star")
    ax2.set_ylim(0, max(10.0, float(df["pct_1_star"].max()) * 1.25))
    ax2.grid(False)
    ax2.spines["top"].set_visible(False)
    ax2.spines["right"].set_visible(True)
    ax2.spines["right"].set_color(GRID)

    handles, lbls = ax.get_legend_handles_labels()
    handles2, lbls2 = ax2.get_legend_handles_labels()
    ax.legend(
        handles + handles2, lbls + lbls2,
        loc="upper right", frameon=True, facecolor="white", edgecolor=GRID, framealpha=0.92,
    )
    ax.set_title("The cost of lateness: review score drops as delay grows")
    fig.text(
        0.01,
        0.01,
        "Order-grain data, deduplicated GMV (v_delivered_orders); sources: outputs/tables/03_delay_bucket_impact.csv.",
        fontsize=8,
        color=SLATE,
    )
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    out = FIGURES_DIR / "02_delay_vs_review.png"
    fig.savefig(out, dpi=200)
    plt.close(fig)
    return str(out)


def plot_rolling_late_rate(plt) -> str | None:
    df = _read_table("04_daily_rolling_sla.csv")
    if df is None or df.empty:
        return None
    df["order_date"] = df["order_date"].astype(str)
    import pandas as pd

    dates = pd.to_datetime(df["order_date"])

    fig, ax = plt.subplots(figsize=(11, 5.4))
    ax2 = ax.twinx()

    ax2.bar(
        dates,
        df["daily_orders"].astype(float),
        color=STEEL,
        width=1.0,
        alpha=0.55,
        label="Daily orders (right)",
        zorder=1,
    )
    rolling = df["rolling_7d_late_rate_pct"].astype(float).copy()
    # The SQL already leaves the rate NULL for incomplete 7-day windows
    # (< 7 calendar days or < 30 orders), so NaN rows simply become gaps.
    ax.plot(
        dates,
        rolling,
        color=NAVY,
        linewidth=2.0,
        label="7-day rolling late rate (left)",
        zorder=4,
    )
    ax.set_ylabel("7-day rolling late rate (%)")
    ax2.set_ylabel("Daily orders (purchase-date cohort)")
    max_rate = float(df["rolling_7d_late_rate_pct"].max())
    max_orders = float(df["daily_orders"].max())
    ax.set_ylim(0, max_rate * 1.28 if max_rate > 0 else 1)
    # Keep the volume bars in the lower ~55% of the plot so the rolling-rate
    # line and its callout sit in clear space above them.
    ax2.set_ylim(0, max_orders * 1.9 if max_orders > 0 else 1)
    ax.set_zorder(ax2.get_zorder() + 1)
    ax.patch.set_visible(False)
    ax.grid(axis="y")
    ax2.grid(False)
    ax2.spines["top"].set_visible(False)
    ax2.spines["right"].set_visible(True)
    ax2.spines["right"].set_color(GRID)

    # Highlight the peak order-volume day.
    peak_idx = df["daily_orders"].astype(float).idxmax()
    peak_date = dates.loc[peak_idx]
    peak_orders = float(df.loc[peak_idx, "daily_orders"])
    peak_rate = float(df.loc[peak_idx, "rolling_7d_late_rate_pct"])
    ax.axvline(peak_date, color=GOLD, linestyle="--", linewidth=1.4, zorder=2)
    # Callout box in the empty upper-left area, arrow pointing at the peak.
    ax.annotate(
        f"Peak day: {peak_date.date()} · {peak_orders:,.0f} orders\n"
        f"7d late rate on that day: {peak_rate:.1f}%",
        xy=(peak_date, peak_rate),
        xytext=(peak_date - pd.Timedelta(days=310), max_rate * 0.97),
        textcoords="data",
        ha="left",
        va="top",
        fontsize=9,
        color=NAVY,
        arrowprops=dict(arrowstyle="->", color=GOLD, lw=1.3,
                        connectionstyle="arc3,rad=-0.15"),
        bbox=dict(boxstyle="round,pad=0.35", fc="white", ec=GRID, alpha=0.95),
    )

    ax.set_title("Peak-season stress: daily volume vs. 7-day rolling late rate")
    handles, lbls = ax.get_legend_handles_labels()
    handles2, lbls2 = ax2.get_legend_handles_labels()
    ax.legend(
        handles + handles2, lbls + lbls2,
        loc="upper right", frameon=True, facecolor="white", edgecolor=GRID, framealpha=0.92,
    )
    fig.autofmt_xdate(rotation=30)
    fig.text(
        0.01,
        0.01,
        "Orders grouped by purchase date; source: outputs/tables/04_daily_rolling_sla.csv.",
        fontsize=8,
        color=SLATE,
    )
    fig.tight_layout(rect=(0, 0.05, 1, 1))
    out = FIGURES_DIR / "03_rolling_late_rate.png"
    fig.savefig(out, dpi=200)
    plt.close(fig)
    return str(out)


def build_charts() -> list[str]:
    plt = _matplotlib()
    FIGURES_DIR.mkdir(parents=True, exist_ok=True)
    produced: list[str] = []
    for fn in (plot_stage_lead_time, plot_delay_vs_review, plot_rolling_late_rate):
        path = fn(plt)
        if path:
            produced.append(path)
            print(f"[plot] {Path(path).name}")
    return produced


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
def main() -> int:
    parser = argparse.ArgumentParser(
        description="Run the Olist delivery bottleneck SQL pipeline and export tables + charts."
    )
    parser.add_argument(
        "--data-dir",
        default=str(ROOT / "data" / "raw"),
        help="Folder containing the 9 Kaggle Olist CSV files (default: data/raw).",
    )
    parser.add_argument(
        "--db-path",
        default=str(DEFAULT_DB),
        help="DuckDB database file path (default: data/olist.duckdb).",
    )
    args = parser.parse_args()

    data_dir = Path(args.data_dir).expanduser()
    if not data_dir.is_absolute():
        data_dir = (Path.cwd() / data_dir).resolve()

    missing = check_inputs(data_dir)
    if missing:
        print("ERROR: missing required Kaggle CSV file(s) in:")
        print(f"  {data_dir}")
        print("Missing:")
        for name in missing:
            print(f"  - {name}")
        print("\nHow to fix:")
        print(f"  1) Download the 9 CSVs from {KAGGLE_URL}")
        print("  2) Unzip them into data/raw/ (or pass --data-dir /path/to/csvs)")
        print("  3) Re-run: python run_pipeline.py")
        return 1

    try:
        import duckdb
    except ImportError:
        print("ERROR: duckdb is not installed.")
        print("Run: python -m pip install -r requirements.txt")
        return 1

    db_path = Path(args.db_path).expanduser()
    if not db_path.is_absolute():
        db_path = (Path.cwd() / db_path).resolve()
    db_path.parent.mkdir(parents=True, exist_ok=True)
    TABLES_DIR.mkdir(parents=True, exist_ok=True)
    FIGURES_DIR.mkdir(parents=True, exist_ok=True)

    print("Olist Delivery Bottleneck pipeline")
    print(f"  data dir : {data_dir}")
    print(f"  database : {db_path}")

    con = duckdb.connect(str(db_path))
    try:
        exported = run_sql(con, duckdb, data_dir)
    finally:
        con.close()

    print(f"\nExported {len(exported)} table(s) to outputs/tables/")

    figures = build_charts()
    print(f"\nRendered {len(figures)} figure(s) to outputs/figures/")

    print("\nDone. Next: check outputs/tables/*.csv and fill the TBD cells in README.md.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
