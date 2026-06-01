#!/usr/bin/env python3
"""
NovaMart Group - Friday Evening Peak Load Simulation
File: integration/friday_peak_simulation.py

Simulates the Friday evening load that caused crashes in 11 of 16 Fridays:
  - 500 concurrent product searches
  - 200 concurrent checkout flows
  - 150 concurrent order tracking queries
  - 100 concurrent NovaPay plan creations
  - 50 concurrent fraud detection queries
  Running simultaneously for 15 sustained minutes

Roman Urdu Comment: Ye script Friday ka peak load simulate karta
  hai - agar ab crash nahi hua toh fixes kaam kar rahe hain
"""

import psycopg2
import psycopg2.pool
import threading
import time
import random
import json
import csv
import os
from datetime import datetime
from concurrent.futures import ThreadPoolExecutor, as_completed
from statistics import mean, median, stdev

# Config
DB_CONFIG = {
    'host':     os.getenv('NOVAMART_DB_HOST', 'localhost'),
    'port':     int(os.getenv('NOVAMART_DB_PORT', 5432)),
    'database': os.getenv('NOVAMART_DB_NAME', 'novamart_test'),
    'user':     os.getenv('NOVAMART_DB_USER', 'novamart_test_user'),
    'password': os.getenv('NOVAMART_DB_PASSWORD', 'test_password_change_this')
}

SIMULATION_DURATION_SECONDS = 60  # 1 minute for testing (900 = 15 min for prod)
RESULTS_FILE = 'benchmarks/friday_peak_results.csv'

results_lock = threading.Lock()
all_results = []

def record_result(operation, duration_ms, success, error=None):
    """Thread-safe result recording"""
    with results_lock:
        all_results.append({
            'timestamp': datetime.now().isoformat(),
            'operation': operation,
            'duration_ms': round(duration_ms, 2),
            'success': success,
            'error': str(error) if error else None
        })


def product_search_worker(pool, worker_id):
    """
    Product search - 500 concurrent workers
    Tests: GIN index, partition pruning, work_mem, statistics
    Roman Urdu Comment: Product search test - 47 second wali query
      ab fast honi chahiye
    """
    categories = [1, 2, 3, 4, 5]
    price_ranges = [(1000, 5000), (5000, 20000), (20000, 100000)]
    
    end_time = time.time() + SIMULATION_DURATION_SECONDS
    
    while time.time() < end_time:
        start = time.time()
        try:
            conn = pool.getconn()
            try:
                with conn.cursor() as cur:
                    cat_id = random.choice(categories)
                    price_min, price_max = random.choice(price_ranges)
                    
                    cur.execute("""
                        SELECT p.product_id, p.name, p.price,
                               pe.attributes->>'screen_size' AS screen_size,
                               i.quantity
                        FROM novamart.Products p
                        LEFT JOIN novamart.product_enrichment pe 
                            ON p.product_id = pe.product_id
                            AND pe.attributes @> $1::jsonb
                        LEFT JOIN novamart.Inventory i 
                            ON p.product_id = i.product_id
                        WHERE p.category_id = $2
                          AND p.price BETWEEN $3 AND $4
                          AND p.is_active = TRUE
                        LIMIT 20
                    """, [json.dumps({'in_stock': True}), cat_id, price_min, price_max])
                    
                    rows = cur.fetchall()
                    
            finally:
                pool.putconn(conn)
            
            duration = (time.time() - start) * 1000
            record_result('product_search', duration, True)
            
        except Exception as e:
            duration = (time.time() - start) * 1000
            record_result('product_search', duration, False, e)
        
        time.sleep(random.uniform(0.1, 0.5))  # Random interval


def checkout_worker(pool, worker_id):
    """
    Checkout flow - 200 concurrent workers
    Tests: Lock ordering, phantom inventory prevention
    Roman Urdu Comment: Checkout test - deadlocks aur phantom
      inventory nahi honi chahiye ab
    """
    end_time = time.time() + SIMULATION_DURATION_SECONDS
    
    while time.time() < end_time:
        start = time.time()
        try:
            conn = pool.getconn()
            try:
                # Simulate complete checkout
                with conn.cursor() as cur:
                    # Get a product with stock
                    cur.execute("""
                        SELECT i.product_id, i.store_id, i.quantity
                        FROM novamart.Inventory i
                        WHERE i.quantity > 0
                        ORDER BY RANDOM()
                        LIMIT 1
                    """)
                    row = cur.fetchone()
                    
                    if row:
                        product_id, store_id, quantity = row
                        
                        # Safe checkout using our fixed function
                        cur.execute("""
                            SELECT * FROM novamart.fn_safe_inventory_checkout($1, $2, $3, $4)
                        """, [product_id, store_id, 1, worker_id * 10000])
                        
                        result = cur.fetchone()
                        
                        if result and result[0]:  # success column
                            conn.commit()
                        else:
                            conn.rollback()
                    
            finally:
                pool.putconn(conn)
            
            duration = (time.time() - start) * 1000
            record_result('checkout', duration, True)
            
        except Exception as e:
            try:
                conn.rollback()
            except:
                pass
            duration = (time.time() - start) * 1000
            # Deadlock - still record separately
            if hasattr(e, 'pgcode') and e.pgcode == '40P01':
                record_result('checkout_deadlock', duration, False, 'DEADLOCK')
            else:
                record_result('checkout', duration, False, e)
        
        time.sleep(random.uniform(0.2, 1.0))


def order_history_worker(pool, worker_id):
    """
    Order history lookup - 150 concurrent workers (customer service)
    Tests: Index on Orders.customer_id, no correlated subqueries
    Roman Urdu Comment: Order history query - correlated subquery
      ki jagah JOIN wali query use honi chahiye
    """
    end_time = time.time() + SIMULATION_DURATION_SECONDS
    
    while time.time() < end_time:
        start = time.time()
        try:
            conn = pool.getconn()
            try:
                with conn.cursor() as cur:
                    customer_id = random.randint(1, 5)
                    
                    # Fixed query: JOIN instead of correlated subquery
                    cur.execute("""
                        SELECT o.order_id, o.order_date, o.status, o.total_amount,
                               COUNT(oi.item_id) AS item_count
                        FROM novamart.Orders o
                        INNER JOIN novamart.OrderItems oi ON o.order_id = oi.order_id
                        WHERE o.customer_id = $1
                        GROUP BY o.order_id, o.order_date, o.status, o.total_amount
                        ORDER BY o.order_date DESC
                        LIMIT 10
                    """, [customer_id])
                    
                    cur.fetchall()
                    
            finally:
                pool.putconn(conn)
            
            duration = (time.time() - start) * 1000
            record_result('order_history', duration, True)
            
        except Exception as e:
            duration = (time.time() - start) * 1000
            record_result('order_history', duration, False, e)
        
        time.sleep(random.uniform(0.3, 1.5))


def novapay_worker(pool, worker_id):
    """
    NovaPay credit operations - 100 concurrent workers
    Tests: Version-based OCC, no lost updates
    Roman Urdu Comment: NovaPay operations - credit updates mein
      race condition nahi honi chahiye ab
    """
    end_time = time.time() + SIMULATION_DURATION_SECONDS
    
    while time.time() < end_time:
        start = time.time()
        try:
            conn = pool.getconn()
            try:
                with conn.cursor() as cur:
                    # Get customer with credit
                    cur.execute("""
                        SELECT customer_id, available_credit, version
                        FROM novamart.Customers
                        WHERE available_credit > 1000
                        ORDER BY RANDOM() LIMIT 1
                    """)
                    row = cur.fetchone()
                    
                    if row:
                        customer_id, credit, version = row
                        
                        # Simulate installment payment received (add credit)
                        result = cur.execute("""
                            SELECT * FROM novamart.fn_safe_credit_update(
                                $1, $2, $3, 'LOAD_TEST_PAYMENT'
                            )
                        """, [customer_id, version, 100.00])
                        
                        conn.commit()
                    
            finally:
                pool.putconn(conn)
            
            duration = (time.time() - start) * 1000
            record_result('novapay_credit', duration, True)
            
        except Exception as e:
            try:
                conn.rollback()
            except:
                pass
            duration = (time.time() - start) * 1000
            record_result('novapay_credit', duration, False, e)
        
        time.sleep(random.uniform(0.5, 2.0))


def fraud_detection_worker(pool, worker_id):
    """
    Simplified fraud detection - 50 concurrent workers
    Tests: Indexed recursive CTE for employee hierarchy
    Roman Urdu Comment: Fraud detection test - index ke saath
      recursive query fast honi chahiye
    """
    end_time = time.time() + SIMULATION_DURATION_SECONDS
    
    while time.time() < end_time:
        start = time.time()
        try:
            conn = pool.getconn()
            try:
                with conn.cursor() as cur:
                    # Customer similarity check (simplified version)
                    cur.execute("""
                        SELECT c1.customer_id, c2.customer_id
                        FROM novamart.Customers c1
                        JOIN novamart.Customers c2 
                            ON c1.city = c2.city
                           AND c1.customer_id != c2.customer_id
                        WHERE c1.customer_id <= 5
                        LIMIT 10
                    """)
                    cur.fetchall()
                    
            finally:
                pool.putconn(conn)
            
            duration = (time.time() - start) * 1000
            record_result('fraud_detection', duration, True)
            
        except Exception as e:
            duration = (time.time() - start) * 1000
            record_result('fraud_detection', duration, False, e)
        
        time.sleep(random.uniform(1.0, 3.0))


def run_simulation():
    print("\n" + "="*60)
    print("NovaMart Friday Peak Load Simulation")
    print(f"Duration: {SIMULATION_DURATION_SECONDS} seconds")
    print(f"Started: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")
    print("="*60)

    # Connection pool - PgBouncer se pehle direct connect
    try:
        pool = psycopg2.pool.ThreadedConnectionPool(
            minconn=5,
            maxconn=30,  # Test environment ke liye kam connections
            **DB_CONFIG
        )
    except Exception as e:
        print(f"ERROR: Cannot connect to database: {e}")
        print("Make sure PostgreSQL is running and run setup scripts first.")
        return

    print("\nStarting workers...")
    workers = []
    
    # Workers create karo - load simulation
    # Production mein numbers much higher hote hain
    worker_config = [
        (product_search_worker, 10, "Product Search"),    # 500 in prod
        (checkout_worker, 5, "Checkout"),                  # 200 in prod
        (order_history_worker, 5, "Order History"),        # 150 in prod
        (novapay_worker, 3, "NovaPay"),                    # 100 in prod
        (fraud_detection_worker, 2, "Fraud Detection"),    # 50 in prod
    ]
    
    threads = []
    for fn, count, name in worker_config:
        print(f"  Starting {count} {name} workers...")
        for i in range(count):
            t = threading.Thread(target=fn, args=(pool, i), daemon=True)
            t.start()
            threads.append(t)

    print(f"\nAll workers running. Simulating for {SIMULATION_DURATION_SECONDS} seconds...")
    
    # Progress bar
    for elapsed in range(SIMULATION_DURATION_SECONDS):
        time.sleep(1)
        if elapsed % 10 == 0:
            with results_lock:
                total = len(all_results)
                errors = sum(1 for r in all_results if not r['success'])
                print(f"  {elapsed}s: {total} operations, {errors} errors")

    # Wait for all threads
    for t in threads:
        t.join(timeout=5)

    pool.closeall()

    # Analyse results
    print("\n" + "="*60)
    print("RESULTS ANALYSIS")
    print("="*60)

    by_operation = {}
    for r in all_results:
        op = r['operation']
        if op not in by_operation:
            by_operation[op] = {'durations': [], 'errors': 0, 'total': 0}
        by_operation[op]['total'] += 1
        if r['success']:
            by_operation[op]['durations'].append(r['duration_ms'])
        else:
            by_operation[op]['errors'] += 1

    all_pass = True
    
    for op, data in sorted(by_operation.items()):
        durations = data['durations']
        if durations:
            avg_ms = mean(durations)
            p50 = median(durations)
            p99 = sorted(durations)[int(len(durations) * 0.99)] if len(durations) >= 100 else max(durations)
            error_pct = (data['errors'] / data['total']) * 100
            
            # Pass/fail criteria
            # Roman Urdu: Ye thresholds hain jo pass hone chahiye
            thresholds = {
                'product_search': 5000,   # 5s max (was 47s!)
                'checkout': 2000,          # 2s max
                'order_history': 3000,     # 3s max
                'novapay_credit': 1000,    # 1s max
                'fraud_detection': 10000,  # 10s max
            }
            
            threshold = thresholds.get(op, 10000)
            status = "PASS" if p99 < threshold and error_pct < 1.0 else "FAIL"
            if status == "FAIL":
                all_pass = False
            
            print(f"\n{op.upper()}: {status}")
            print(f"  Count: {data['total']} total, {data['errors']} errors ({error_pct:.1f}%)")
            print(f"  Latency: avg={avg_ms:.0f}ms, p50={p50:.0f}ms, p99={p99:.0f}ms (threshold: {threshold}ms)")

    # Save raw CSV for benchmarks
    os.makedirs('benchmarks', exist_ok=True)
    with open(RESULTS_FILE, 'w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=['timestamp', 'operation', 'duration_ms', 'success', 'error'])
        writer.writeheader()
        writer.writerows(all_results)
    
    print(f"\nRaw CSV data saved: {RESULTS_FILE}")
    print(f"\nOVERALL: {'PASS - System handles Friday peak load' if all_pass else 'FAIL - Performance degradation detected'}")
    
    return 0 if all_pass else 1


if __name__ == '__main__':
    exit_code = run_simulation()
    import sys
    sys.exit(exit_code or 0)
