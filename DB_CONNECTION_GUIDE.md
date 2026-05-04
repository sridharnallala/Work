# Database Connection Guide — 01stgdb01 (Staging)

## Prerequisites

- Windows OS with access to Credential Manager
- Oracle SQL Developer, TOAD, or SQL*Plus installed
- Network access to `01stgdb01`

## Step 1: Store Credentials in Windows Credential Manager

1. Open **Credential Manager**:
   - Press `Win + R` → type `control /name Microsoft.CredentialManager` → Enter
2. Click **Windows Credentials** tab
3. Click **Add a generic credential** under Generic Credentials:
   - **Internet or network address**: `01stgdb01`
   - **User name**: `ADAPTIVE`
   - **Password**: *(your database password)*
4. Click **OK** to save

## Step 2: Connect via Oracle SQL Developer

| Field          | Value                              |
|----------------|------------------------------------|
| Connection Name| `01stgdb01 - ADAPTIVE`             |
| Username       | `ADAPTIVE`                         |
| Password       | *(stored in Windows Credentials)*  |
| Hostname       | `01stgdb01`                        |
| Port           | `1521`                             |
| Service Name   | *(check with DBA if unsure)*       |

## Step 3: Verify Grants

Before running the materialized view script, confirm the required grants are in place:

```sql
-- Run as APPS/DBA to grant required privileges to ADAPTIVE
GRANT SELECT ON apps.gl_access_sets          TO ADAPTIVE;
GRANT SELECT ON apps.gl_access_set_ledgers   TO ADAPTIVE;
GRANT SELECT ON apps.gl_periods              TO ADAPTIVE;
GRANT SELECT ON apps.gl_ledger_relationships TO ADAPTIVE;
GRANT SELECT ON apps.gl_ledgers              TO ADAPTIVE;
GRANT SELECT ON apps.gl_coa_mappings         TO ADAPTIVE;
GRANT SELECT ON apps.gl_code_combinations    TO ADAPTIVE;
GRANT SELECT ON apps.gl_balances             TO ADAPTIVE;
GRANT SELECT ON apps.fnd_flex_values_vl      TO ADAPTIVE;
GRANT SELECT ON apps.gl_cons_rollup_ranges_v TO ADAPTIVE;
GRANT SELECT ON apps.gl_cons_segment_map_v   TO ADAPTIVE;
GRANT CREATE MATERIALIZED VIEW               TO ADAPTIVE;
```

## Step 4: Deploy the Materialized View

Once connected to `01stgdb01` as the `ADAPTIVE` user, execute:

```
@XXNAT_ADPT_TRIAL_BALANCE_MV.sql
```

## Notes

- `01stgdb01` is the **staging** database host.
- The materialized view refreshes daily at 2 AM (see Step 5 in the SQL script).
- For manual refresh: `EXEC DBMS_MVIEW.REFRESH('ADAPTIVE.XXNAT_ADPT_TRIAL_BALANCE_MV', 'C');`
