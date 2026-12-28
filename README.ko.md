# Olist 배송 병목 분석 — 실행 가이드 (한국어)

이 저장소는 Olist(브라질 이커머스) 공개 데이터로 **배송 지연 병목·리뷰/매출 영향·셀러 리스크·SLA 버퍼 정책**을 분석하는 SQL + Python 포트폴리오 프로젝트입니다.
English portfolio README는 [`README.md`](README.md)에 있으며, **실제 Kaggle Olist 데이터(9개 CSV, 주문 99,441건)로 파이프라인을 돌린 검증 결과가 채워져 있습니다**(실행일 2026-12-28, `TBD` 자리표시자 0개). 이 문서는 같은 결과를 다시 재현하거나 데이터를 바꿔 다시 돌릴 때 쓰는 설치·실행 가이드입니다.

```
1단계  Kaggle에서 CSV 9개 다운로드 → data/raw/ 에 넣기
2단계  pip install -r requirements.txt → python run_pipeline.py
3단계  outputs/ 결과 확인 → README.md 의 숫자 검증(이미 채워져 있음) → GitHub push
```

---

## 1단계 — Kaggle 데이터 다운로드

1. Kaggle 계정으로 로그인한 뒤 데이터셋 페이지로 이동합니다.
   - https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce
2. **Download** 버튼을 눌러 ZIP 파일을 받고 압축을 풉니다.
3. 아래 9개 CSV 파일이 나오는지 확인합니다. (압축을 풀면 하위 폴더가 하나 더 생길 수 있으니 파일만 꺼내면 됩니다.)

| 파일명 | 내용 |
|---|---|
| `olist_orders_dataset.csv` | 주문 상태·주문/승인/출고/배송/예정일 타임스탬프 |
| `olist_order_items_dataset.csv` | 주문 품목·판매자·`shipping_limit_date`·가격·운임 |
| `olist_order_payments_dataset.csv` | 결제 수단·할부·결제 금액 |
| `olist_order_reviews_dataset.csv` | 리뷰 점수·작성/응답 시각 |
| `olist_customers_dataset.csv` | 고객 ID·우편번호 앞자리·주(州) |
| `olist_sellers_dataset.csv` | 판매자 ID·우편번호 앞자리·주(州) |
| `olist_products_dataset.csv` | 상품 카테고리·무게·크기 |
| `product_category_name_translation.csv` | 포르투갈어 → 영어 카테고리명 |
| `olist_geolocation_dataset.csv` | 우편번호 앞자리별 위도/경도 |

4. 9개 파일을 모두 프로젝트의 `data/raw/` 폴더에 복사합니다.

```bash
# 프로젝트 폴더 기준
cp ~/Downloads/olist_*.csv ~/Downloads/product_category_name_translation.csv data/raw/
ls data/raw/      # 9개 CSV + .gitkeep 이 보이면 OK
```

> `data/raw/` 안의 CSV는 `.gitignore`로 GitHub에 올라가지 않게 막혀 있습니다. (Kaggle 데이터 재배포 금지 조건 + 저장소 용량)

---

## 2단계 — 파이프라인 실행

### 2-1. 환경 준비

- Python **3.10 이상** 권장 (테스트 환경: Python 3.12)
- 필요한 패키지: `duckdb`, `pandas`, `matplotlib` (`requirements.txt`)

```bash
python -m pip install -r requirements.txt
```

가상환경을 쓰면 더 깔끔합니다:

```bash
python -m venv .venv
source .venv/bin/activate        # Windows: .venv\Scripts\activate
python -m pip install -r requirements.txt
```

### 2-2. 실행

```bash
python run_pipeline.py
```

옵션:

```bash
python run_pipeline.py --data-dir /경로/CSV들        # 기본값: data/raw
python run_pipeline.py --db-path data/olist.duckdb  # 기본값: data/olist.duckdb
```

### 2-3. 실행 결과

- `sql/00 … 06` 7개 파일이 순서대로 실행되고, 결과 테이블 **22개**가 `outputs/tables/`에 CSV로 저장됩니다.
- 차트 **3개**가 `outputs/figures/`에 PNG로 생성됩니다.
  - `01_stage_lead_time.png` — 정시/지연 주문의 단계별 평균 소요일 (승인 지연·셀러 처리·운송)
  - `02_delay_vs_review.png` — 지연 구간별 평균 리뷰 점수와 1점 비율
  - `03_rolling_late_rate.png` — 일별 주문량과 7일 이동 지연율 (피크일 표시)
- 소요 시간: 일반 노트북에서 1~3분 내외입니다.

실행 중 **`Fontconfig error ...`** 메시지는 리눅스 컨테이너에서 차트 폰트 캐시를 못 찾을 때 나는 경고로, 차트 생성에는 영향이 없습니다. (차트는 영문 라벨로 그려 한글 폰트 문제를 피했습니다.)

CSV가 없으면 DB를 건드리기 전에 어떤 파일이 빠졌는지 목록과 해결 방법을 출력하고 종료합니다.

---

## 3단계 — README.md 숫자 검증 (필요할 때만 다시 채우기)

`README.md`의 **4. Results** 표는 실제 Kaggle 데이터 실행 결과로 이미 채워져 있습니다. 이 표는 나중에 데이터를 바꿔 다시 돌렸을 때 `outputs/tables/`의 CSV와 `README.md`를 대조하기 위한 매핑입니다. 각 표 아래("Source:")에 적힌 CSV를 열어 값만 옮겨 적으면 됩니다. 표끼리 같은 계산이니 헤더 이름만 보고 복사하면 됩니다.

| README 절 | 채울 파일 (`outputs/tables/`) | 읽는 방법 |
|---|---|---|
| 4.1 데이터 품질 | `00_dq_table_profile.csv`, `00_dq_fanout_risk.csv`, `00_dq_cohort_attrition.csv`, `00_dq_negative_durations.csv`, `00_dq_view_grain_check.csv` | 각 표에 적힌 `Source column` 열 이름 그대로 찾기 |
| 4.2 Q1 단계별 리드타임 | `01_stage_lead_time_by_geo_split.csv` | `geo_scope='overall'` 6행 → 단계별 `mean_days`, `p50_days`, `p90_days`, `p95_days`; `same_state`/`cross_state`는 해당 2행의 `total_actual`·`delay` |
| 4.3 Q2 병목 | `02_late_vs_ontime_bottleneck.csv`, `02_late_order_root_cause_mix.csv`, `02_delayed_lanes_ranking.csv` | 첫 표는 `promise_outcome` 두 행을 열로; 두 번째는 `driver_class` 4행; 세 번째는 위에서 5행 (`late_rate_rank`, `lane`, `n_orders`, `late_rate_pct`, `avg_delay_days_all`) |
| 4.4 Q3 리뷰·매출 | `03_delay_bucket_impact.csv` | `delay_bucket` 6행. "GMV in late buckets" = `late_1_2`·`late_3_7`·`late_8p`의 `gmv_total` 합, "% of GMV in late buckets" = 같은 세 행의 `gmv_share_pct` 합 |
| 4.5 Q4 롤링 SLA | `04_daily_rolling_sla.csv`, `04_weekly_sla_wow.csv`, `04_monthly_sla_mom.csv` | 일별 파일에서 `daily_orders` 최댓값 행(피크일)과 `rolling_7d_late_rate_pct` 최댓값 행; 주별 파일에서 `is_partial_week=false`인 행 중 최대 `weekly_late_rate_pct`, 최대 `wow_orders_growth_pct`, 최대 `wow_late_rate_delta_pp`; 월별 파일에서 `monthly_orders` 최댓값 행 |
| 4.6 Q5 셀러 리스크 | `05_risk_quartile_calibration.csv`, `05_prior_rate_decile_next_order.csv`, `05_pit_leakage_check.csv`, `05_seller_risk_watchlist.csv` | 분위표 4행; decile 1·10의 `next_order_late_rate_pct`; 위반 수 두 개의 합(0이면 통과); 워치리스트 1행의 `seller_id` |
| 4.7 Q6 SLA 버퍼 | `06_promise_buffer_simulation.csv`, `06_lane_risk_quartiles.csv` | 정책 7행을 표 순서대로; 마지막 줄은 `train_lane_quartile=1` 행의 `top_lanes_quartile_1` |

- 4.1의 "Grain check"는 `00_dq_view_grain_check.csv`의 `grain_ok` 열이 모든 행에서 `true`인지 확인하면 됩니다.
- 모든 숫자는 **CSV에 적힌 그대로** 옮기고, 반올림·추정·기억으로 고치지 않습니다.
- 실제 데이터에서는 `02_late_order_root_cause_mix.csv`에 `same_day_boundary` 행이 **없습니다**(0건). 예정일이 자정 타임스탬프라 달력상 지연 주문은 모두 1일 이상 늦기 때문에 이 분류가 나오지 않습니다.
- Q4의 `rolling_7d_late_rate_pct`는 7일 창이 완전하고 주문이 30건 이상일 때만 값이 있습니다(초기 1건 시절의 100% 같은 왜곡 방지). `wow_comparable=false`인 주는 WoW 증감이 비어 있습니다.
- 다 채웠다면 `README.md`에서 `TBD` 검색으로 남은 자리표시자가 없는지 확인하세요.

```bash
grep -n "TBD" README.md    # 결과 없음 → 완료
```

---

## 4단계 — GitHub에 올리기 (업데이트)

저장소는 이미 GitHub `calvin2001/olist-delivery-bottleneck-sql` (`main`)에 올라가 있습니다. 파이프라인·SQL·README를 수정한 뒤에는 아래처럼 결과물만 다시 커밋·푸시하면 됩니다.

```bash
cd olist-delivery-bottleneck-sql
git status                     # data/raw/*.csv, data/*.duckdb 가 안 보이는지 확인!
git add outputs/tables outputs/figures README.md README.ko.md sql run_pipeline.py
git commit -m "feat: re-run pipeline on real Olist dataset"
git push origin main
```

처음부터 새 저장소로 만들 때는 예전 방식 그대로 `git init` → `gh repo create ... --source=. --remote=origin --push`를 써도 됩니다.

**커밋해도 되는 것 / 안 되는 것**

| 경로 | 커밋 여부 | 이유 |
|---|---|---|
| `data/raw/*.csv` | ❌ (`.gitignore` 처리됨) | Kaggle 데이터 재배포 제한·용량 |
| `data/olist.duckdb` | ❌ (`.gitignore` 처리됨) | 로컬 DB 재생성 가능 |
| `outputs/tables/*.csv`, `outputs/figures/*.png` | ✅ 커밋 권장 | README의 표·차트 이미지가 GitHub에서 바로 보이게 하려면 필요 |
| `.gitkeep` | ✅ | 빈 폴더 유지용 |

push 후 GitHub 저장소 페이지에서 `README.md`의 차트 3장이 정상 표시되는지 확인하세요.

---

## 부록 A — 내보내는 테이블 22개

| SQL 파일 | CSV |
|---|---|
| `00_load_and_dq.sql` | `00_dq_table_profile.csv`, `00_dq_fanout_risk.csv`, `00_dq_timestamp_nullity.csv`, `00_dq_order_status_distribution.csv`, `00_dq_negative_durations.csv`, `00_dq_cohort_attrition.csv`, `00_dq_view_grain_check.csv` |
| `01_stage_lead_time.sql` | `01_stage_lead_time_by_geo_split.csv`, `01_stage_lead_time_by_outcome.csv` |
| `02_bottleneck_attribution.sql` | `02_late_vs_ontime_bottleneck.csv`, `02_late_order_root_cause_mix.csv`, `02_delayed_lanes_ranking.csv` |
| `03_review_and_revenue_impact.sql` | `03_delay_bucket_impact.csv` |
| `04_rolling_sla_and_peak.sql` | `04_daily_rolling_sla.csv`, `04_weekly_sla_wow.csv`, `04_monthly_sla_mom.csv` |
| `05_seller_risk_ranking.sql` | `05_risk_quartile_calibration.csv`, `05_prior_rate_decile_next_order.csv`, `05_seller_risk_watchlist.csv`, `05_pit_leakage_check.csv` |
| `06_promise_buffer_simulation.sql` | `06_promise_buffer_simulation.csv`, `06_lane_risk_quartiles.csv` |

## 부록 B — SQL 내보내기 규칙 (직접 수정할 때)

- SQL 파일에서 SELECT 앞에 `-- @export: 파일명.csv` 주석을 두면 `run_pipeline.py`가 그 결과를 `outputs/tables/파일명.csv`로 저장합니다.
- 이 주석이 없는 문장(테이블/뷰 생성, `SET` 등)은 실행만 합니다.
- 새 분석을 추가하려면 `sql/`에 `07_*.sql` 파일을 만들면 파일명 정렬 순서대로 자동 실행됩니다.
- 데이터 폴더는 SQL 안에서 `getvariable('data_dir')`로 참조합니다. (`run_pipeline.py`가 `--data-dir` 값을 넣어 줌)

## 부록 C — 자주 막히는 점

| 증상 | 원인 / 해결 |
|---|---|
| `ERROR: missing required Kaggle CSV file(s)` | 9개 CSV가 `data/raw/`에 다 있지 않음. 목록을 보고 빠진 파일 복사 |
| `ERROR: duckdb is not installed` | `python -m pip install -r requirements.txt` 실행 (가상환경을 켰는지 확인) |
| CSV를 넣었는데 `\ufeff` 컬럼 오류 | 파이프라인이 DuckDB `read_csv_auto`로 읽으며 BOM을 자동 처리합니다. CSV를 직접 편집해 인코딩이 바뀐 경우 저장을 `UTF-8`로 |
| 차트 한글이 깨짐 | 차트 라벨은 전부 영문이라 문제 없음. 직접 한글 라벨을 추가할 때만 한글 폰트 설치 필요 |
| 실행 후 `data/raw/.gitkeep`, `outputs/*/.gitkeep`가 사라진 것처럼 보임 | 삭제된 것이 아님. 결과 파일과 함께 그대로 있음 |
| Windows에서 `--data-dir` 경로 오류 | 경로를 따옴표로 감싸기: `python run_pipeline.py --data-dir "C:\Users\...\olist"` |
| `04_daily_rolling_sla.csv`의 `rolling_7d_late_rate_pct`가 비어 있다 | 의도된 가드입니다. 7일 창이 7일을 다 채우지 못하거나 창 안 주문이 30건 미만이면 NULL로 둡니다. |
| `04_weekly_sla_wow.csv`의 WoW 열이 비어 있다 | `wow_comparable=false`인 주(앞뒤 주가 온전한 7일 주간이 아니거나 직전 주가 100건 미만)는 증감을 주지 않습니다. |
| `02_late_order_root_cause_mix.csv`에 `same_day_boundary` 행이 없다 | 실제 데이터에서 0건이라 행 자체가 없습니다(부록 3단계 참고). |

---

## 제출 전 체크리스트

- [ ] Kaggle CSV 9개를 `data/raw/`에 넣고 `python run_pipeline.py`가 오류 없이 끝났다
- [ ] `outputs/tables/`에 CSV 22개, `outputs/figures/`에 PNG 3개가 생겼다
- [ ] `00_dq_view_grain_check.csv`의 `grain_ok`가 전부 `true`다
- [ ] `README.md`의 결과 숫자를 `outputs/tables/` CSV와 대조했다 (`grep TBD README.md` 결과 없음)
- [ ] 차트 3장이 `README.md`에서 정상 표시된다
- [ ] `git status`에 `data/raw/*.csv`와 `*.duckdb`가 없다
- [ ] GitHub에 push했다
