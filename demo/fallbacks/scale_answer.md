# Fallback: Claude's answer from the J11c dry run

Captured 2026-12-16 (run 2, final prompt). The data is static, so the numbers will be the same on the day.

**Size (Nov 29 – Dec 15, all 17 days)**
- **Log lines:** 250,000,000
- **Distinct users:** 750,000
- **Distinct tenants:** 1,999

The count query read all 250M rows in 6.1 s.

**Dec 15: tenant × endpoint pairs with at least 200 requests, worst p95 latency** (7,619 pairs met the threshold; 2.3 s, 14.2M rows read)

| # | Tenant | Endpoint | p95 (ms) | Requests |
|---|---|---|---|---|
| 1 | tnt_0021 | /v1/payroll/reports/export | 959 | 238 |
| 2 | tnt_0026 | /v1/payroll/reports/export | 955 | 207 |
| 3 | tnt_0025 | /v1/payroll/reports/export | 946 | 231 |
| 4 | tnt_0020 | /v1/payroll/reports/export | 923 | 239 |
| 5 | tnt_0009 | /v1/payroll/reports/export | 867 | 518 |
| 6 | tnt_0014 | /v1/payroll/reports/export | 858 | 363 |
| 7 | tnt_0556 | /v1/payroll/runs | 846 | 275 |
| 8 | tnt_0023 | /v1/payroll/reports/export | 830 | 212 |
| 9 | tnt_0002 | /v1/payroll/reports/export | 821 | 2,013 |
| 10 | tnt_0007 | /v1/payroll/reports/export | 808 | 659 |

The payroll report export endpoint is slow for many tenants, which makes it an endpoint problem, not a tenant one.

**Lookup of req_c4d8bacdd44f03dd:** 1.28 s across all 17 days (250M rows), reading only 242,600 rows. The request: 2026-12-12 12:00:00.001Z, api-gateway, tnt_0033, `GET /v1/employees`, status 200, 10 ms.

Tool path (5 calls, ~30 s): list_sources → describe_source → table (count, distinct users and tenants) → table (p95 by tenant × endpoint, having ≥200) → search (request_id).
