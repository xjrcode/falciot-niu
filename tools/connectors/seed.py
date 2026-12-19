from pathlib import Path
import duckdb

out = Path("/export")
new = out / "new.duckdb"
new.unlink(missing_ok=True)
with duckdb.connect(str(new)) as db:
    db.execute("""CREATE TABLE sales AS SELECT '007' AS num, code,
                  1.2300::DECIMAL(20,4) AS amount FROM read_csv('demo.csv')""")
    db.execute("COPY sales TO '/export/sales.parquet' (FORMAT PARQUET)")
    db.execute("""CREATE TABLE wide AS SELECT i AS id, """ +
               ", ".join(f"i * {n} AS field_{n:03}" for n in range(1, 180)) +
               " FROM range(1, 501) t(i)")
new.replace(out / "fixture.duckdb")

# A small invented store to try DuckDB by hand: tables with keys and foreign keys, and the same orders as Parquet
# and CSV files to read with external access on (read_parquet('…/orders.parquet')).
store = out / "new-store.duckdb"
store.unlink(missing_ok=True)
with duckdb.connect(str(store)) as db:
    db.execute("SELECT setseed(0.42)")
    db.execute("""CREATE TABLE customers (id INTEGER PRIMARY KEY, name VARCHAR NOT NULL, email VARCHAR, city VARCHAR,
                  accepts_marketing BOOLEAN, created_at TIMESTAMP)""")
    db.execute("""INSERT INTO customers SELECT i,
                  ['Aina','Pau','Marta','Jordi','Laia','Biel','Nuria','Oriol','Clara','Arnau'][1 + i % 10] || ' ' ||
                  ['Serra','Vidal','Puig','Soler','Riera','Ferrer','Mas','Roca'][1 + (i * 7) % 8],
                  'customer' || i || '@example.com',
                  ['Girona','Lleida','Tarragona','Vic','Manresa','Reus'][1 + i % 6],
                  i % 3 = 0, TIMESTAMP '2025-01-01' + INTERVAL (i * 3) DAY
                  FROM range(1, 81) t(i)""")
    db.execute("""CREATE TABLE products (id INTEGER PRIMARY KEY, title VARCHAR NOT NULL, status VARCHAR,
                  price DECIMAL(10,2), stock INTEGER, tags VARCHAR[])""")
    db.execute("""INSERT INTO products SELECT i,
                  ['Oak','Linen','Wool','Clay','Cork','Felt'][1 + i % 6] || ' ' ||
                  ['lamp','chair','basket','cup','rug','shelf','vase','stool'][1 + (i * 5) % 8] || ' ' || i,
                  ['active','draft','archived'][1 + (i % 7 = 0)::INT + (i % 11 = 0)::INT],
                  round(5 + random() * 195, 2), (random() * 120)::INT,
                  [['home','kitchen','garden','kids'][1 + i % 4]]
                  FROM range(1, 121) t(i)""")
    db.execute("""CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id),
                  status VARCHAR, created_at TIMESTAMP, note VARCHAR)""")
    db.execute("""INSERT INTO orders SELECT i, 1 + (random() * 79)::INT,
                  ['paid','pending','refunded','shipped'][1 + (random() * 3)::INT],
                  TIMESTAMP '2026-01-01' + INTERVAL (i * 13) HOUR,
                  CASE WHEN i % 9 = 0 THEN 'Leave it at the door' END
                  FROM range(1, 501) t(i)""")
    db.execute("""CREATE TABLE order_lines (order_id INTEGER REFERENCES orders(id), line INTEGER,
                  product_id INTEGER REFERENCES products(id), quantity INTEGER, PRIMARY KEY (order_id, line))""")
    db.execute("""INSERT INTO order_lines SELECT o.id, l, 1 + (random() * 119)::INT, 1 + (random() * 3)::INT
                  FROM orders o, range(1, 4) t(l) WHERE l <= 1 + o.id % 3""")
    db.execute("""CREATE VIEW order_totals AS SELECT o.id, c.name, o.status, sum(l.quantity * p.price) AS total
                  FROM orders o JOIN customers c ON c.id = o.customer_id
                  JOIN order_lines l ON l.order_id = o.id JOIN products p ON p.id = l.product_id
                  GROUP BY ALL""")
    db.execute("COPY orders TO '/export/orders.parquet' (FORMAT PARQUET)")
    db.execute("COPY customers TO '/export/customers.csv' (HEADER)")
store.replace(out / "store.duckdb")
