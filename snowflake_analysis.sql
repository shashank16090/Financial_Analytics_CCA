-- ============================================================================
-- SNOWFLAKE ANALYSIS SQL FILE (FIXED)
-- Financial Analytics CCA - Roll Number R = 50
-- Stocks: DMART, ZOMATO (ETERNAL.NS), KOTAKBANK, NTPC, BRITANNIA
-- Benchmark: NSEI (NIFTY 50) | Crypto: SOL
-- Parameters: Rf=6.0%, VaR conf=99%, horizon=7 days, max weight=30%,
--             PD=1%, Recovery=65%, LGD=35%, EAD=₹7,00,000
-- ============================================================================

-- STEP 1: Setup warehouse, database, schema (run once)
CREATE WAREHOUSE IF NOT EXISTS fa_wh
  WAREHOUSE_SIZE='XSMALL' AUTO_SUSPEND=60 AUTO_RESUME=TRUE;

CREATE DATABASE IF NOT EXISTS fa_db;
CREATE SCHEMA IF NOT EXISTS fa_db.market;

USE WAREHOUSE fa_wh;
USE DATABASE fa_db;
USE SCHEMA market;

-- STEP 2: Verify raw prices table load
SELECT ticker, COUNT(*) AS row_count,
       MIN(trade_date) AS first_date,
       MAX(trade_date) AS last_date
FROM fa_db.market.all_prices
GROUP BY ticker
ORDER BY ticker;

-- STEP 3: Data Cleaning — identify missing values and duplicates (SQL)
-- Missing close prices per ticker
SELECT ticker, COUNT(*) AS missing_close_count
FROM fa_db.market.all_prices
WHERE close IS NULL OR high IS NULL OR low IS NULL OR open IS NULL
GROUP BY ticker
ORDER BY ticker;

-- Duplicate rows per ticker/date
SELECT ticker, trade_date, COUNT(*) AS dup_count
FROM fa_db.market.all_prices
GROUP BY ticker, trade_date
HAVING COUNT(*) > 1
ORDER BY ticker, trade_date;

-- Total rows before cleaning
SELECT COUNT(*) AS total_rows_before_cleaning FROM fa_db.market.all_prices;

-- STEP 4: Cleaned prices table — forward-fill missing prices only (never returns)
CREATE OR REPLACE TABLE fa_db.market.clean_prices AS
WITH deduped AS (
  SELECT DISTINCT ticker, trade_date, open, high, low, close, volume
  FROM fa_db.market.all_prices
),
filled AS (
  SELECT ticker, trade_date,
         COALESCE(open, LAST_VALUE(open IGNORE NULLS) OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS open,
         COALESCE(high, LAST_VALUE(high IGNORE NULLS) OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS high,
         COALESCE(low, LAST_VALUE(low IGNORE NULLS) OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS low,
         COALESCE(close, LAST_VALUE(close IGNORE NULLS) OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS close,
         volume
  FROM deduped
)
SELECT * FROM filled;

-- Rows after cleaning
SELECT COUNT(*) AS total_rows_after_cleaning FROM fa_db.market.clean_prices;

-- STEP 5: Align all instruments to common trading dates
CREATE OR REPLACE TABLE fa_db.market.aligned_prices AS
WITH all_dates AS (
  SELECT DISTINCT trade_date FROM fa_db.market.clean_prices
),
tickers AS (
  SELECT DISTINCT ticker FROM fa_db.market.clean_prices
),
date_ticker AS (
  SELECT d.trade_date, t.ticker
  FROM all_dates d CROSS JOIN tickers t
),
prices_joined AS (
  SELECT dt.trade_date, dt.ticker,
         cp.open, cp.high, cp.low, cp.close, cp.volume
  FROM date_ticker dt
  LEFT JOIN fa_db.market.clean_prices cp
    ON dt.ticker = cp.ticker AND dt.trade_date = cp.trade_date
),
prices_filled AS (
  SELECT trade_date, ticker,
         COALESCE(open, LAST_VALUE(open IGNORE NULLS) OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS open,
         COALESCE(high, LAST_VALUE(high IGNORE NULLS) OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS high,
         COALESCE(low, LAST_VALUE(low IGNORE NULLS) OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS low,
         COALESCE(close, LAST_VALUE(close IGNORE NULLS) OVER (
           PARTITION BY ticker ORDER BY trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS close,
         volume
  FROM prices_joined
)
SELECT * FROM prices_filled
WHERE close IS NOT NULL
ORDER BY ticker, trade_date;

-- Row counts per instrument after alignment
SELECT ticker, COUNT(*) AS aligned_rows,
       MIN(trade_date) AS first_date,
       MAX(trade_date) AS last_date
FROM fa_db.market.aligned_prices
GROUP BY ticker
ORDER BY ticker;

-- STEP 6: Daily log returns view using LAG window function (Part B)
CREATE OR REPLACE VIEW fa_db.market.returns AS
SELECT ticker, trade_date, close,
       LN(close / LAG(close) OVER (PARTITION BY ticker ORDER BY trade_date)) AS log_ret
FROM fa_db.market.aligned_prices;

-- Verify returns view: null count per ticker
SELECT ticker, COUNT(*) AS total_rows,
       COUNT(log_ret) AS non_null_returns,
       COUNT(*) - COUNT(log_ret) AS null_returns
FROM fa_db.market.returns
GROUP BY ticker
ORDER BY ticker;

-- ============================================================================
-- PART C — DESCRIPTIVE & DISTRIBUTIONAL ANALYSIS
-- ============================================================================
CREATE OR REPLACE VIEW fa_db.market.v_descriptive_stats AS
SELECT ticker,
       ROUND(AVG(log_ret) * 100, 4) AS mean_daily_pct,
       ROUND(MEDIAN(log_ret) * 100, 4) AS median_daily_pct,
       ROUND(STDDEV(log_ret) * 100, 4) AS vol_daily_pct,
       ROUND(SKEW(log_ret), 4) AS skewness,
       ROUND(KURTOSIS(log_ret), 4) AS excess_kurtosis,
       COUNT(*) AS n_returns
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker <> 'NSEI' AND ticker <> 'SOL'
GROUP BY ticker
ORDER BY ticker;

SELECT * FROM fa_db.market.v_descriptive_stats;

-- ============================================================================
-- PART D — EXPLORATORY ANALYSIS & VISUALIZATION
-- ============================================================================
-- 5x5 correlation matrix of stock daily returns
CREATE OR REPLACE VIEW fa_db.market.v_corr_matrix AS
SELECT a.ticker AS stock_1, b.ticker AS stock_2,
       ROUND(CORR(a.log_ret, b.log_ret), 4) AS correlation
FROM fa_db.market.returns a
JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.ticker <> 'NSEI' AND b.ticker <> 'NSEI'
  AND a.ticker <> 'SOL' AND b.ticker <> 'SOL'
  AND a.ticker < b.ticker
GROUP BY a.ticker, b.ticker
ORDER BY a.ticker, b.ticker;

SELECT * FROM fa_db.market.v_corr_matrix;

-- Base-100 normalised price index per instrument
CREATE OR REPLACE VIEW fa_db.market.v_norm100 AS
SELECT ticker, trade_date,
       ROUND(100 * close / FIRST_VALUE(close) OVER (PARTITION BY ticker ORDER BY trade_date), 2) AS idx100
FROM fa_db.market.aligned_prices;

-- ============================================================================
-- PART E — RISK ANALYTICS
-- ============================================================================
CREATE OR REPLACE VIEW fa_db.market.v_var_hs AS
SELECT ticker,
       ROUND(-PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 100, 4) AS var_1d_pct,
       ROUND(-PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 100 * 1000000, 0) AS var_1d_inr,
       ROUND(-PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 100 * SQRT(7), 4) AS var_7d_pct,
       ROUND(-PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 100 * SQRT(7) * 1000000, 0) AS var_7d_inr
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker <> 'NSEI' AND ticker <> 'SOL'
GROUP BY ticker
ORDER BY ticker;

SELECT * FROM fa_db.market.v_var_hs;

-- Parametric (normal) VaR
CREATE OR REPLACE VIEW fa_db.market.v_var_parametric AS
SELECT ticker,
       ROUND(STDDEV(log_ret) * 100, 4) AS daily_vol_pct,
       ROUND(2.326 * STDDEV(log_ret) * 100, 4) AS var_1d_pct,
       ROUND(2.326 * STDDEV(log_ret) * 100 * 1000000, 0) AS var_1d_inr,
       ROUND(2.326 * STDDEV(log_ret) * 100 * SQRT(7), 4) AS var_7d_pct,
       ROUND(2.326 * STDDEV(log_ret) * 100 * SQRT(7) * 1000000, 0) AS var_7d_inr
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker <> 'NSEI' AND ticker <> 'SOL'
GROUP BY ticker
ORDER BY ticker;

SELECT * FROM fa_db.market.v_var_parametric;

-- Credit risk scenario: EL = PD × LGD × EAD
CREATE OR REPLACE VIEW fa_db.market.v_credit_risk AS
SELECT
  0.01 AS pd,
  0.35 AS lgd,
  700000 AS ead,
  ROUND(0.01 * 0.35 * 700000, 0) AS expected_loss_inr,
  0.03 AS stressed_pd,
  ROUND(0.03 * 0.35 * 700000, 0) AS stressed_expected_loss_inr,
  ROUND((0.03 * 0.35 * 700000) / (0.01 * 0.35 * 700000), 2) AS stress_multiplier;

SELECT * FROM fa_db.market.v_credit_risk;

-- ============================================================================
-- PART F — PORTFOLIO ANALYTICS
-- ============================================================================
-- Beta vs NIFTY 50 using REGR_SLOPE
CREATE OR REPLACE VIEW fa_db.market.v_beta AS
SELECT s.ticker,
       ROUND(REGR_SLOPE(s.log_ret, m.log_ret), 4) AS beta_vs_nifty
FROM fa_db.market.returns s
JOIN fa_db.market.returns m ON s.trade_date = m.trade_date
WHERE s.ticker <> 'NSEI' AND m.ticker = 'NSEI'
  AND s.ticker <> 'SOL'
GROUP BY s.ticker
ORDER BY s.ticker;

SELECT * FROM fa_db.market.v_beta;

-- 30-day rolling volatility for DMART
CREATE OR REPLACE VIEW fa_db.market.v_rolling_vol_30 AS
SELECT trade_date,
       ROUND(STDDEV(log_ret) OVER (
         ORDER BY trade_date
         ROWS BETWEEN 29 PRECEDING AND CURRENT ROW
       ) * 100, 4) AS roll_vol_30_pct
FROM fa_db.market.returns
WHERE ticker = 'DMART'
ORDER BY trade_date;

SELECT * FROM fa_db.market.v_rolling_vol_30 LIMIT 10;

-- ============================================================================
-- PART G — ADVANCED APPLICATION
-- ============================================================================
-- Anomaly detection: 3-sigma outlier days per stock (|z-score| > 3)
CREATE OR REPLACE VIEW fa_db.market.v_anomalies AS
WITH stats AS (
  SELECT ticker, AVG(log_ret) AS m, STDDEV(log_ret) AS s
  FROM fa_db.market.returns
  WHERE log_ret IS NOT NULL
  GROUP BY ticker
)
SELECT r.ticker, r.trade_date,
       ROUND(r.log_ret * 100, 4) AS log_ret_pct,
       ROUND((r.log_ret - x.m) / NULLIF(x.s, 0), 2) AS z_score
FROM fa_db.market.returns r
JOIN stats x ON r.ticker = x.ticker
WHERE r.log_ret IS NOT NULL
  AND r.ticker <> 'NSEI' AND r.ticker <> 'SOL'
  AND ABS(r.log_ret - x.m) > 3 * x.s
ORDER BY r.ticker, r.trade_date;

-- Anomaly day count per stock
CREATE OR REPLACE VIEW fa_db.market.v_anomaly_count AS
SELECT ticker, COUNT(*) AS outlier_days
FROM fa_db.market.v_anomalies
GROUP BY ticker
ORDER BY ticker;

SELECT * FROM fa_db.market.v_anomaly_count;

-- Crypto (SOL) volatility and kurtosis vs stocks
CREATE OR REPLACE VIEW fa_db.market.v_crypto_stats AS
SELECT ticker,
       ROUND(STDDEV(log_ret) * 100, 4) AS daily_vol_pct,
       ROUND(KURTOSIS(log_ret), 4) AS excess_kurtosis
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker = 'SOL'
GROUP BY ticker;

SELECT * FROM fa_db.market.v_crypto_stats;

-- POWER BI READY VIEWS (optional)
CREATE OR REPLACE VIEW fa_db.market.v_stats AS
SELECT ticker,
       ROUND(AVG(log_ret) * 100, 3) AS mean_pct,
       ROUND(STDDEV(log_ret) * 100, 3) AS vol_pct,
       ROUND(SKEW(log_ret), 3) AS skewness,
       ROUND(KURTOSIS(log_ret), 3) AS excess_kurt
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL
GROUP BY ticker;

-- End of SQL file
-- ============================================================================
