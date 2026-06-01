/**
 * NovaMart Group - NovaPay Credit Service (Fixed)
 * File: src/middleware/novapay_credit_service.js
 * 
 * Fixes:
 *   1. Lost update problem - concurrent available_credit updates
 *   2. Version-based optimistic concurrency control
 *   3. Retry on version conflict (max 5 attempts, exponential backoff)
 * 
 * Previous state:
 *   - Read available_credit
 *   - Compute new value
 *   - Write new value  <- RACE CONDITION: last writer wins!
 *   Result: 2,847 accounts with wrong balances, 14 hrs/week manual fixes
 * 
 * Roman Urdu Comment: Pehle last-writer-wins race condition thi
 *   ab version check se conflict detect karte hain aur retry karte hain
 */

'use strict';

const MAX_CREDIT_RETRY = 5;

/**
 * Safe credit update using optimistic concurrency control
 * 
 * How it works:
 *   1. Read current balance + version number
 *   2. Compute new balance
 *   3. UPDATE WHERE version = expected_version (atomic check+write)
 *   4. If 0 rows updated -> version changed (someone else updated) -> retry
 *   5. If 1 row updated -> success
 * 
 * Roman Urdu Comment: Version number se pata chalta hai ke koi
 *   aur bhi update kar raha hai - conflict pe retry karo
 * 
 * @param {Object} pool - pg pool
 * @param {number} customerId
 * @param {number} creditDelta - positive = credit add karo, negative = deduct
 * @param {string} operation - 'PAYMENT_RECEIVED' | 'PLAN_CREATED' | 'PLAN_PAYOFF' | etc.
 * @param {string} reference - transaction reference ID for audit trail
 */
async function safeUpdateCredit(pool, customerId, creditDelta, operation, reference) {
    let attempt = 0;
    
    while (attempt < MAX_CREDIT_RETRY) {
        attempt++;
        const client = await pool.connect();
        
        try {
            // Step 1: Current state read karo (version ke saath)
            // Roman Urdu: Pehle current version pata karo
            const readResult = await client.query(
                `SELECT available_credit, version
                 FROM novamart.Customers
                 WHERE customer_id = $1`,
                [customerId]
            );

            if (readResult.rows.length === 0) {
                throw new Error(`Customer ${customerId} not found`);
            }

            const { available_credit, version } = readResult.rows[0];
            const newBalance = parseFloat(available_credit) + parseFloat(creditDelta);

            // Validate - credit negative nahi ho sakta
            if (newBalance < 0) {
                throw new Error(
                    `Insufficient credit. Current: ${available_credit}, Delta: ${creditDelta}, ` +
                    `Would be: ${newBalance}`
                );
            }

            // Step 2: Conditional update - sirf tabhi write karo jab version same ho
            // Roman Urdu: Version match kare tabhi update karo
            const updateResult = await client.query(
                `UPDATE novamart.Customers
                 SET available_credit = $1,
                     version = version + 1,
                     last_credit_update = NOW()
                 WHERE customer_id = $2
                   AND version = $3`,  // Yahi OCC ka core hai
                [newBalance, customerId, version]
            );

            if (updateResult.rowCount === 0) {
                // Version mismatch - kisi ne pehle update kar diya
                // Roman Urdu: Doosre ne update kar diya pehle - retry karo
                const delay = 50 * Math.pow(2, attempt - 1);
                console.warn(
                    `Credit update conflict for customer ${customerId} ` +
                    `(attempt ${attempt}/${MAX_CREDIT_RETRY}). ` +
                    `Version was ${version}. Retrying in ${delay}ms...`
                );
                
                if (attempt >= MAX_CREDIT_RETRY) {
                    throw new Error(
                        `Failed to update credit for customer ${customerId} ` +
                        `after ${MAX_CREDIT_RETRY} attempts due to concurrent updates`
                    );
                }
                
                await sleep(delay);
                continue; // Loop back and retry
            }

            // Step 3: Audit log mein record karo
            // Roman Urdu: Har credit change ko audit log mein save karo
            await client.query(
                `INSERT INTO novamart.credit_audit_log 
                 (customer_id, operation, credit_delta, old_balance, new_balance, reference, created_at)
                 VALUES ($1, $2, $3, $4, $5, $6, NOW())`,
                [customerId, operation, creditDelta, available_credit, newBalance, reference]
            );

            // Success!
            return {
                success: true,
                customerId,
                oldBalance: parseFloat(available_credit),
                newBalance,
                operation,
                attemptsNeeded: attempt
            };

        } finally {
            client.release();
        }
    }
}

/**
 * Batch credit update for payroll/payday weekend
 * 
 * Used when multiple installment plans for same customer
 * are processed simultaneously on payday weekends.
 * Max observed: 8 concurrent updates for one customer.
 * 
 * Roman Urdu Comment: Payday pe ek customer ke multiple plans
 *   process hote hain - yeh function unhe safely handle karta hai
 */
async function processBatchCreditUpdates(pool, updates) {
    const results = [];
    const errors = [];

    // Sequential processing within same customer, parallel across customers
    // Customer ke within serialization zaroori hai
    const byCustomer = {};
    for (const update of updates) {
        if (!byCustomer[update.customerId]) {
            byCustomer[update.customerId] = [];
        }
        byCustomer[update.customerId].push(update);
    }

    // Each customer's updates sequentially (correct)
    // Different customers in parallel (fast)
    const customerPromises = Object.entries(byCustomer).map(
        async ([customerId, customerUpdates]) => {
            for (const update of customerUpdates) {
                try {
                    const result = await safeUpdateCredit(
                        pool,
                        parseInt(customerId),
                        update.delta,
                        update.operation,
                        update.reference
                    );
                    results.push(result);
                } catch (err) {
                    errors.push({ customerId, error: err.message, update });
                }
            }
        }
    );

    await Promise.all(customerPromises);

    return {
        processed: results.length,
        failed: errors.length,
        results,
        errors
    };
}

/**
 * Create credit audit log table (run once on setup)
 * Roman Urdu Comment: Audit table - har credit change yahan record hoga
 */
async function ensureAuditTable(client) {
    await client.query(`
        CREATE TABLE IF NOT EXISTS novamart.credit_audit_log (
            log_id          BIGSERIAL PRIMARY KEY,
            customer_id     INT NOT NULL,
            operation       VARCHAR(50) NOT NULL,
            credit_delta    NUMERIC(12,2) NOT NULL,
            old_balance     NUMERIC(12,2),
            new_balance     NUMERIC(12,2),
            reference       VARCHAR(100),
            created_at      TIMESTAMP DEFAULT NOW()
        );
        CREATE INDEX IF NOT EXISTS idx_credit_audit_customer 
            ON novamart.credit_audit_log (customer_id, created_at DESC);
    `);
}

const sleep = (ms) => new Promise(resolve => setTimeout(resolve, ms));

module.exports = { safeUpdateCredit, processBatchCreditUpdates, ensureAuditTable };
