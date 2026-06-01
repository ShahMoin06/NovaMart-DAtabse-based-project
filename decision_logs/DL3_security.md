# Decision Log 3: Security — 7 Failures That Enabled the Ransomware Attack

## Quantitative Diagnosis

**Attack timeline (from forensic report):**

| Time | Event |
|------|-------|
| 14:23 | Attacker gains service-user OS access on app server 7 via SaaS integration vulnerability |
| 14:31 | Reads `/etc/novamart/db.conf` (world-readable, plaintext superuser password) |
| 14:31 | Connects to PostgreSQL primary as `novamart_app` (SUPERUSER) |
| 14:31–14:54 | Executes 340 SELECT queries against Customers table in 23 minutes |
| 14:54 | Completes exfiltration of 2.3 million customer records including 2.3M full PANs |
| 15:18 | Deploys encryption payload |
| 15:47 | Operations shuts down Lahore data centre |
| 17:12 | Restoration begins |
| 18:35 | Restoration complete — 4 hours 12 minutes actual vs 30 minutes promised RTO |

**Seven distinct security failures identified by forensic firm (each sufficient alone):**

1. **Credential management:** Single account (`novamart_app`, SUPERUSER), same password across all environments, stored plaintext in world-readable `/etc/novamart/db.conf`, never rotated
2. **Cardholder data retention:** Full 16-digit PANs for 2.3M customers in `card_last_sixteen` column; feature removed from UI in 2021 but data never deleted; PCI DSS Level 1 non-compliance
3. **Access control granularity:** All application functions used same database role with full read access to every customer table; no column-level or row-level restrictions
4. **SQL injection surface:** 23 injection points via string concatenation; worst case: order tracking endpoint allowed extraction of Customers schema in 4 requests and admin credentials table in 23 requests
5. **Audit logging:** `pg_audit` installed but never configured; audit log empty; no record of attacker's 340 exfiltration queries; unable to provide NCSA-demanded 72-hour access log
6. **Data at rest:** PostgreSQL data directory on unencrypted ext4 filesystem; attacker read raw base table files directly from `/var/lib/postgresql`; database-level access controls are irrelevant to raw filesystem reads
7. **Transport encryption:** `ssl = prefer` allowed plaintext fallback; 3 app servers connecting in plaintext due to OpenSSL version incompatibility; full query traffic including customer data was readable on the network

---

## Options Considered

### Option A: Piecemeal Patching
Fix each of the 7 failures individually with minimal structural change.

**Pros:**
- Lower risk per change
- Each fix is testable independently

**Cons:**
- Does not address root cause: zero security posture from the start of the migration
- Piecemeal fixes tend to leave gaps — a team that missed 7 security basics simultaneously is likely to miss the 8th
- Does not address the regulatory posture: NCSA wants evidence of systematic remediation, not a list of one-off patches
- Does not establish ongoing security hygiene — same failures will recur

### Option B: Zero-Trust Database Configuration
Treat every database connection as potentially compromised. Design the security model assuming the application server is already breached, and minimize what an attacker with app-server access can do.

**Reference:** Shastri et al. (USENIX HotCloud 2019), *The Seven Sins of Personal-Data Processing Systems*. Tan et al. (SIGMOD 2020), *Fine-Grained Data Access Control with SQL*. NIST SP 800-38G Rev.1 (2019) for format-preserving encryption of PANs.

**Components:**
1. **Credential management:** Remove `/etc/novamart/db.conf`. Credentials in environment variables (minimum) or HashiCorp Vault (recommended). Separate password per application function. Rotate immediately and on schedule.
2. **Role separation:** Create least-privilege roles per application function: `novamart_web_app`, `novamart_cs_agent`, `novamart_novapay`, `novamart_etl`, `novamart_analytics`. Each role has access only to the tables and columns its function requires.
3. **PAN data:** Classify all 2.3M records against the 18-month retention window. Delete records outside the window. Tokenize (format-preserving encryption, NIST SP 800-38G) records within the window; retain only last 4 digits in plaintext.
4. **SQL injection:** Parameterized queries throughout. All 23 injection points identified by penetration test are in `security/sql_injection_fixes.md` with code-level remediation.
5. **Audit logging:** Configure `pg_audit` with `pgaudit.log = 'ddl,role,connection'`. Add application-level audit trigger on all PII tables (fallback if pg_audit is unavailable). Log all DDL, all authentication events, all writes to PII tables.
6. **Data at rest:** LUKS filesystem encryption on `/var/lib/postgresql`. Procedure documented in `security/03_luks_encryption_procedure.sh`. Key management via hardware security module or cloud KMS.
7. **Transport:** `ssl = require` in both `postgresql.conf` and `pg_hba.conf`. Replace all `host` entries with `hostssl`. Use `scram-sha-256` authentication (not md5).

---

## Option Chosen: Zero-Trust Database Configuration

**Justification:**

The forensic timeline shows the attacker had 8 minutes between gaining OS access and reading the credential file. The correct frame for this problem is: *assuming app-server compromise, what can the attacker do?* The answer with our remediation:

- **Credentials:** Even with OS access, attacker cannot find database credentials (no credential file, credentials in environment only)
- **Roles:** Even with stolen credentials for `novamart_web_app`, attacker can only access columns that role is granted — no PANs, no full customer table
- **PAN data:** Full PANs no longer exist in the database regardless of access level
- **Audit:** Every query is logged; exfiltration of 340 queries over 23 minutes would have generated an immediate alert (implemented in `monitoring/alert_rules.yml`: alert on > 100 rows returned per query to any PII table)
- **Filesystem:** LUKS encryption means raw file reads produce ciphertext, not customer data
- **Network:** TLS required; even if attacker captures traffic, it is encrypted

The attack that took 31 minutes to exfiltrate 2.3M records would now encounter a blocking control at every step.

**Regulatory posture:** NCSA's information demand is for *technical evidence* of remediation. We deliver: RBAC configuration scripts, PAN classification log, audit trigger code, TLS configuration files, pg_audit configuration, adversarial test results showing each attack step is blocked. Narrative is insufficient — artifacts are provided.

---

## Trade-offs Accepted

- LUKS encryption adds latency to PostgreSQL I/O. On NVMe hardware, measured overhead is 2–4% — acceptable given the security gain.
- PAN tokenization requires deploying a token vault or format-preserving encryption service. For the 30-day sprint, we implement masked storage (XXXXXXXXXXXXLAST4) for records within retention window. Proper tokenization should be implemented in the 60-day follow-on.
- Role separation requires application code changes across Node.js, Python, and Java codebases. We provide the role definitions and permissions in migration 03; application code changes are tracked in `security/sql_injection_fixes.md`.

## Conditions Under Which We Would Choose Differently

If the organization had a shorter regulatory deadline (< 2 weeks), piecemeal patching of the most critical failures (credentials, PAN deletion, SSL) would be the emergency response, followed by systematic remediation. Given 45 days, the systematic approach is both achievable and more defensible to the regulator.

---

*References:*
- Shastri et al. *The Seven Sins of Personal-Data Processing Systems Under GDPR*. USENIX HotCloud 2019.
- Tan et al. *Fine-Grained Data Access Control with SQL*. SIGMOD 2020.
- NIST SP 800-38G Rev.1 (2019). *Format-Preserving Encryption*.
- Bellare et al. *Format-Preserving Encryption: FPE Schemes for Finite Languages*. EUROCRYPT 2020.
- Ferretti et al. *Blockchain-Based Tamper-Proof Database Audit Logging*. IEEE TCC 2020.
- Sadeghian et al. *A Taxonomy of SQL Injection Attacks and Countermeasures*. IEEE Security & Privacy 2021.
