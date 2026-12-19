# Mock EPP database (EPP_Mock)

A stand-in for the Enterprise Product Portfolio (EPP) database, used to develop and test the EPP name-based
reconciliation that drives the SCCM lifecycle automation (Discovery → Archive → Deletion). Records are named after the
`SCANTEST` objects on the CAS (`CM_CAS`), so each reconciliation outcome and cleanup scenario has a real SCCM object to
test against.

## Deploy

```powershell
.\Deploy-EppMock.ps1 -SqlInstance reporting-sql.example\INSTANCE           # create DB + schema, then RESET seed data
.\Deploy-EppMock.ps1 -SqlInstance reporting-sql.example\INSTANCE -SkipSeed # schema only; keeps current records
```

Replace the example instance before deploying and in `epp-source.mock.json`.

| File | Purpose |
|---|---|
| `000_create_database.sql` | Creates `EPP_Mock` (`Latin1_General_CI_AS`) if missing |
| `010_schema.sql` | Schema `epp`, tables, `vw_CurrentLifecycle`, `usp_SetItemStatus`, role `epp_reader` |
| `020_seed_data.sql` | **Deletes and re-inserts** all mock records (ItemIds 1000–1022) |
| `epp-source.mock.json` | Source/column/type/status mapping for the lifecycle engine |

## Schema

- `epp.LifecycleStatusCode`: EPP's own status codes. These are deliberately different from the normalized statuses.
- `epp.CatalogItem`: one row per EPP item. `ItemKind` is `APP`, `PKG` or `NULL` (kind not recorded).
- `epp.CatalogItemLifecycle`: status history. A row with `EffectiveTo IS NULL` holds the current status.
- `epp.vw_CurrentLifecycle`: the only object the engine should read (`epp_reader` role).

The column and status names here deliberately differ from the engine's names. The engine must get them from
`epp-source.mock.json`; nothing is hardcoded.

## Status mapping

| EPP code | Meaning | Normalized status |
|---|---|---|
| `PROD` | In Production | Active |
| `DEV` | In Development | Unknown |
| `RTP` | Retirement Pending | Pending Retirement |
| `EOL` | End of Life | Retired |
| `DECOM` | Decommissioned | Retired |
| `LGLHOLD` | Legal Hold | *(unmapped → Unrecognized Status)* |

## Expected reconciliation against CM_CAS

| SCCM object | Type | Expected outcome | EPP status |
|---|---|---|---|
| SCANTEST - 7-Zip 23.01 | App | Matched (the `... UAT` record must not match) | Active |
| SCANTEST - Adobe Reader DC | App | Matched after trim + case-insensitive compare | Active |
| SCANTEST - EPP - Defender Definition Update | App | Matched | Retired |
| SCANTEST - EPP - Endpoint Protection Client 4.10 | App | Matched | Active |
| SCANTEST - EPP - Endpoint Protection Client 4.8 | App | Matched | Retired |
| SCANTEST - Notepad++ 8.6 | App | Matched (8.5 record must not match) | Pending Retirement |
| SCANTEST - Retired - Legacy Reporting Client | App | **Status Conflict** (EOL vs PROD) | Conflict |
| SCANTEST - Staging - Active App | App | Matched | Active |
| SCANTEST - Staging - Orphaned App A | App | **Ambiguous** (2 records, same status) | — |
| SCANTEST - Staging - Orphaned App B | App | **Unrecognized Status** (LGLHOLD) | Unknown |
| SCANTEST - EPP - Endpoint Protection Active | Pkg | Matched | Active |
| SCANTEST - EPP - Legacy Package (Cancelled) | Pkg | Matched | Retired |
| SCANTEST - Legacy Tool | Pkg | Matched to the PKG record only (an APP record with the same name is PROD) | Retired |
| SCANTEST - Retired - Old Utility | Pkg | Matched | Retired |
| SCANTEST - Staging - Orphaned Package | Pkg | Matched on name only (EPP `ItemKind` is NULL) | Retired |
| Configuration Manager Client Package | Pkg | Matched | Active |
| Other built-in packages, USMT | Pkg | **Not Found** | Not Found |

EPP-only records (`SCANTEST - Visio 2016`, `SCANTEST - New Tool (Pilot)`, `Notepad++ 8.5`, `7-Zip 23.01 UAT`) have no
SCCM object and must never be matched.

To test **Lookup Error**, point `connection.database` at a database that doesn't exist, or deny `epp_reader`.

## Dependency scenarios this data drives (CM_CAS references)

| Parent (task sequence / collection) | Child references → EPP status | Scenario |
|---|---|---|
| TS `SCANTEST - Retired - Server 2012 Build` | Legacy Package (Cancelled) → Retired | B: one child; report it, parent evaluated normally |
| TS `SCANTEST - Server Build With Legacy EPP` | Legacy Package (Cancelled) → Retired | B, and the child is **shared** by 2 TSs, so it must not be deleted while still referenced |
| TS `SCANTEST - Retired - Win10 Build` | Legacy Tool (Pkg) → Retired | B |
| TS `SCANTEST - Staging - Orphaned Package TS` | Orphaned Package → Retired (type-less match) | B |
| TS `SCANTEST - Win11 Standard Build` | Endpoint Protection Active → Active | Not eligible; Active child is retained |
| Collection `Retired - Targets Active Package` | Old Utility (Retired) + Win10 Build TS | A: more than one deployment; remove only the Retired reference |
| Collection `EPP - Policy Workstations` | Endpoint Protection Active → Active | Not eligible |

## Revalidation tests

Change a status between the evaluation and execution phases to check the engine re-reads EPP before any (dry-run)
delete:

```sql
EXEC EPP_Mock.epp.usp_SetItemStatus @ItemId = 1018, @StatusCode = 'PROD',
     @ChangedBy = N'EXAMPLE\tester', @ChangeReason = N'Revalidation test: Old Utility reinstated';
```

Run `.\Deploy-EppMock.ps1` again with your `-SqlInstance` to reset all records.
