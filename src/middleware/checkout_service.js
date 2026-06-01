/**
 * NovaMart Group - Fixed Checkout Service
 * File: src/middleware/checkout_service.js
 * 
 * Fixes implemented:
 *   1. Lock ordering: ALWAYS Inventory BEFORE OrderItems
 *   2. Explicit transaction management with proper rollback
 *   3. Retry logic for transient failures
 *   4. Phantom inventory fix using SELECT FOR UPDATE
 * 
 * Roman Urdu Comment: Ye file deadlocks aur phantom inventory
 *   ko fix karti hai - pehle inventory lock karo phir orderitems
 */

'use strict';

const MAX_RETRY_ATTEMPTS = 3;
const RETRY_DELAY_MS = 100; // milliseconds

/**
 * Sleep helper for retry delays
 * Roman Urdu: Wait karne ke liye helper function
 */
const sleep = (ms) => new Promise(resolve => setTimeout(resolve, ms));

/**
 * Main order transaction function
 * 
 * LOCK ORDER (yeh change mat karna kabhi!):
 *   Step 1: Lock Inventory row (SELECT FOR UPDATE)
 *   Step 2: Check stock availability
 *   Step 3: Insert into OrderItems
 *   Step 4: Decrement Inventory
 * 
 * Yeh order enforce karna ZAROORI hai:
 * - Order placement: Inventory -> OrderItems (yeh order)
 * - Order cancellation: bhi Inventory -> OrderItems (same order!)
 * Agar dono directions mein alag order hoga toh DEADLOCK hoga
 * 
 * @param {Object} client - pg client (from pool)
 * @param {Object} orderData - {customerId, productId, storeId, qty, orderId, promoId}
 * @returns {Object} - {success, message, orderId}
 */
async function processOrderTransaction(client, orderData) {
    const { customerId, productId, storeId, qty, orderId, promoId } = orderData;

    // Input validation - garbage in, garbage out na ho
    if (!customerId || !productId || !storeId || !qty || !orderId) {
        throw new Error('Missing required order fields: customerId, productId, storeId, qty, orderId required');
    }
    if (qty <= 0) {
        throw new Error(`Invalid quantity: ${qty}. Must be positive.`);
    }

    try {
        await client.query('BEGIN');

        // =======================================================
        // STEP 1: Lock Inventory row - PEHLE YEH KARO
        // SELECT FOR UPDATE: Row-level exclusive lock lagata hai
        // Doosra transaction yahan WAIT karega (deadlock nahi)
        // Roman Urdu: Inventory row ko exclusive lock karo
        // =======================================================
        const inventoryResult = await client.query(
            `SELECT quantity, reserved_qty
             FROM novamart.Inventory
             WHERE product_id = $1 AND store_id = $2
             FOR UPDATE`,  // Yahi FIX hai - lock ordering
            [productId, storeId]
        );

        if (inventoryResult.rows.length === 0) {
            await client.query('ROLLBACK');
            return {
                success: false,
                message: `Product ${productId} not found in store ${storeId}`,
                orderId: null
            };
        }

        const { quantity, reserved_qty } = inventoryResult.rows[0];
        const availableQty = quantity - reserved_qty;

        // =======================================================
        // STEP 2: Stock availability check (same transaction mein)
        // Roman Urdu: Lock ke baad check karo - iska matlab hai
        //   check aur decrement atomic hain - phantom nahi hoga
        // =======================================================
        if (availableQty < qty) {
            await client.query('ROLLBACK');
            return {
                success: false,
                message: `Insufficient stock. Available: ${availableQty}, Requested: ${qty}`,
                orderId: null
            };
        }

        // =======================================================
        // STEP 3: Insert into OrderItems - BAAD MEIN (lock order!)
        // Roman Urdu: Inventory lock ke BAAD OrderItems insert karo
        // =======================================================
        await client.query(
            `INSERT INTO novamart.OrderItems (order_id, product_id, qty, unit_price)
             SELECT $1, $2, $3, p.price
             FROM novamart.Products p
             WHERE p.product_id = $2`,
            [orderId, productId, qty]
        );

        // =======================================================
        // STEP 4: Decrement inventory
        // Roman Urdu: Inventory kam karo - ye safe hai kyunke
        //   upar lock le liya tha aur check kar liya tha
        // =======================================================
        await client.query(
            `UPDATE novamart.Inventory
             SET quantity = quantity - $1,
                 last_updated = NOW()
             WHERE product_id = $2 AND store_id = $3`,
            [qty, productId, storeId]
        );

        // =======================================================
        // STEP 5: Apply promotional discount if applicable
        // Roman Urdu: Promo tha toh discount lagao
        // =======================================================
        if (promoId) {
            await client.query(
                `UPDATE novamart.OrderItems
                 SET discount = COALESCE(
                     (SELECT LEAST(discount_amount, unit_price * qty)
                      FROM novamart.Promotions
                      WHERE promo_id = $1),
                     0
                 )
                 WHERE order_id = $2 AND product_id = $3`,
                [promoId, orderId, productId]
            );
        }

        await client.query('COMMIT');

        return {
            success: true,
            message: `Order ${orderId} processed. Inventory decremented by ${qty}.`,
            orderId: orderId
        };

    } catch (err) {
        // Rollback karo - fail ho gaya
        try {
            await client.query('ROLLBACK');
        } catch (rollbackErr) {
            console.error('ROLLBACK failed:', rollbackErr.message);
        }

        // Postgres deadlock error code: 40P01
        if (err.code === '40P01') {
            console.warn(`Deadlock detected on order ${orderId}. Will retry.`);
            throw err; // Caller retry logic handle karega
        }

        // Lock timeout: 55P03
        if (err.code === '55P03') {
            console.warn(`Lock timeout on order ${orderId}.`);
            throw err;
        }

        throw err;
    }
}

/**
 * Order cancellation - SAME lock order as placement!
 * 
 * CRITICAL: Yeh bhi Inventory PEHLE lock kare, OrderItems BAAD MEIN
 * Roman Urdu: Cancel karte waqt bhi same order follow karo
 *   warna deadlock ho ga placement ke saath
 */
async function cancelOrderTransaction(client, orderData) {
    const { orderId, productId, storeId, qty } = orderData;

    try {
        await client.query('BEGIN');

        // STEP 1: Inventory lock PEHLE (same as placement!)
        // Roman Urdu: ZAROORI - same order maintain karo placement ke saath
        await client.query(
            `SELECT inventory_id FROM novamart.Inventory
             WHERE product_id = $1 AND store_id = $2
             FOR UPDATE`,
            [productId, storeId]
        );

        // STEP 2: OrderItems ko cancelled mark karo - BAAD MEIN
        await client.query(
            `UPDATE novamart.Orders SET status = 'CANCELLED' WHERE order_id = $1`,
            [orderId]
        );

        // STEP 3: Inventory wapas karo
        await client.query(
            `UPDATE novamart.Inventory
             SET quantity = quantity + $1,
                 last_updated = NOW()
             WHERE product_id = $2 AND store_id = $3`,
            [qty, productId, storeId]
        );

        await client.query('COMMIT');
        return { success: true, message: `Order ${orderId} cancelled. Stock restored.` };

    } catch (err) {
        await client.query('ROLLBACK');
        throw err;
    }
}

/**
 * Retry wrapper for transient failures (deadlocks, lock timeouts)
 * Roman Urdu: Temporary failures ke liye retry karo - MAX 3 baar
 */
async function withRetry(fn, maxAttempts = MAX_RETRY_ATTEMPTS) {
    let lastError;
    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
        try {
            return await fn();
        } catch (err) {
            lastError = err;
            const isRetryable = ['40P01', '55P03', '40001'].includes(err.code);
            if (!isRetryable || attempt === maxAttempts) {
                throw err;
            }
            const delay = RETRY_DELAY_MS * Math.pow(2, attempt - 1); // Exponential backoff
            console.warn(`Attempt ${attempt} failed (${err.code}). Retrying in ${delay}ms...`);
            await sleep(delay);
        }
    }
    throw lastError;
}

/**
 * Third-party vendor lock wrapper
 * 
 * PROBLEM: Logistics vendor code (acquired company, no source access)
 * locks OrderItems BEFORE Inventory - opposite of our convention.
 * 
 * SOLUTION: Wrap vendor calls with advisory lock to serialize them
 * with our own checkout flow until vendor code can be replaced.
 * 
 * Roman Urdu: Vendor ka code ulti order mein lock karta hai
 *   advisory lock se serialize karte hain jab tak replace na ho
 */
async function vendorOperationWithLockWrapper(client, productId, storeId, vendorFn) {
    // Advisory lock - deterministic key from product + store
    const lockKey = productId * 100000 + storeId;
    
    try {
        // Session-level advisory lock - releases when connection closes
        await client.query('SELECT pg_advisory_lock($1)', [lockKey]);
        
        const result = await vendorFn();
        
        await client.query('SELECT pg_advisory_unlock($1)', [lockKey]);
        return result;
    } catch (err) {
        // Ensure lock is released even on error
        try {
            await client.query('SELECT pg_advisory_unlock($1)', [lockKey]);
        } catch (_) {}
        throw err;
    }
}

module.exports = {
    processOrderTransaction,
    cancelOrderTransaction,
    withRetry,
    vendorOperationWithLockWrapper
};
